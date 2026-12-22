package agent;

import js.node.Buffer;
import data.inst.EntityInstance;
import data.inst.LayerInstance;

/** Same as the UI, coordinates are in cells of the project default grid **/
private typedef Region = { cx:Int, cy:Int, wid:Int, hei:Int }

typedef ToolCallback = (content:Array<Dynamic>, isError:Bool)->Void;

/**
	The tools exposed to agents by McpServer. They work on the project opened in the Editor, unsaved changes included.
	Throwing a String reports an error to the agent.
**/
class AgentTools {
	static inline var MAX_WAIT_S = 10;
	static inline var MAX_SAVE_S = 120;
	static inline var MAX_TEXT_LENGTH = 40000;

	var editor(get,never) : Editor; inline function get_editor() return Editor.ME;
	var project(get,never) : data.Project; inline function get_project() return Editor.ME.project;

	/** Last history state written by an agent in each level, to never undo the work of the user **/
	var lastAgentStates : Map<String, Array<Dynamic>> = new Map();

	/** Operations of the last refused edit, so that only the wrong ones have to be sent again **/
	var refusedEdit : Null<{ levelIid:String, ops:Array<Dynamic> }>;

	var defTools = new DefTools();
	/** State of each level after an agent undo, as long as redo is possible **/
	var redoStates : Map<String, Dynamic> = new Map();

	public function new() {}


	public static var INSTRUCTIONS = [
		"Reads and edits the project currently opened in LDtk, live. The user sees every edit as it happens and may be editing at the same time.",
		"Never write the .ldtk file yourself for level edits: use `edit`. Changes are only written to disk by `save`.",
		"Start with `status`, then use brief:true. Levels, layers and entities are referenced by identifier. `level` defaults to the level the user is viewing.",
		"Regions and cells are [cx, cy, width, height] in grid cells, with 0,0 at the top-left of the level. Entity x/y are pixels in the level, at the pivot of the entity.",
		"Entities are listed as {Identifier: [[iid, x, y, {fields}, [width,height]], ...]}, without empty fields or default size, or as {fields, at:[[iid,x,y],...]} when they share the same fields. iids are shortened: use them as they are.",
		"Painting an IntGrid layer re-runs auto-layer rules automatically: never paint tiles that rules already generate.",
		"Look before choosing: `entity_pictures` shows sprites by name, `tileset_picture` shows tile coordinates.",
		"One `edit` call is all-or-nothing and is a single undo step: group related operations. Pass view:true to check the result in the same call.",
		"Everything returned stays in your context: ask for the region, layers or query you need. Pictures cost about width*height/750 tokens.",
	].join("\n");


	static var LEVEL = { type:"string" };
	static var REGION = { type:"array", items:{ type:"integer" }, description:"[cx,cy,w,h]. Default: whole level" };
	static var LAYERS = { type:"array", items:{ type:"string" } };
	static var IIDS = { type:"boolean", description:"false: entities are only [x, y, ...], when you don't need to change them one by one" };
	static var SIZE = { type:"integer", description:"Longest side in px. Default: 1000. Prefer a smaller region to a bigger picture." };


	static inline function def(name:String, readOnly:Bool, description:String, properties:Dynamic, ?required:Array<String>, destructive=false) : Dynamic {
		var schema : Dynamic = { type:"object", properties:properties, additionalProperties:false };
		if( required!=null )
			schema.required = required;
		return {
			name: name,
			description: description,
			inputSchema: schema,
			annotations: { readOnlyHint:readOnly, destructiveHint:destructive, openWorldHint:false },
		}
	}

	public static var DEFINITIONS : Array<Dynamic> = [
		def("status", true,
			"Project overview: what the user is viewing and has selected, unsaved state, levels as [width, height in cells, worldX, worldY in px, depth if not 0], layers by type with IntGrid values and tilesets.",
			{ brief:{ type:"boolean", description:"Without levels and layers" } }
		),
		def("find_defs", true,
			"Search definitions. Entities: size in px, pivot if not [0.5,1], tags, fields (\"?\" if optional). Tilesets: image, size in cells, grid. Enums: values.",
			{
				kind: { type:"string", "enum":["entity","tileset","enum"] },
				query: { type:"string", description:"Words that must all be in the identifier or tags" },
				limit: { type:"integer", description:"Default: 40" },
			},
			["kind"]
		),
		def("read_level", true,
			"Content of a level. Cells are rows of characters starting at `at`, with a legend, in the format `edit` accepts. Sparse tiles are {\"tileId\" or \"tileId,flip\": [[cx,cy],...]}. `stacks` are cells with several tiles: [cx, cy, tiles from bottom to top], and a space in rows.",
			{ level:LEVEL, region:REGION, layers:LAYERS, iids:IIDS }
		),
		def("screenshot", true,
			"Picture of a level as LDtk renders it, with cell coordinates along the edges.",
			{
				level: LEVEL,
				region: REGION,
				layers: LAYERS,
				grid: { type:"boolean", description:"Default: true" },
				size: SIZE,
			}
		),
		def("edit", false, [
			"Edit one level. Nothing is applied if any operation is invalid. CELLS is rect:[cx,cy,w,h], rects:[[cx,cy,w,h],...] or cells:[[cx,cy],...], and border:true only keeps the outline of rects. Operations (field `op`):",
			"- intgrid: {layer, value, CELLS} or {layer, at:[cx,cy], rows:[\"##..\"], legend:{\"#\":\"Wall\"}}. value: identifier or number, 0 erases. In rows, '.' erases and a space leaves the cell untouched.",
			"- tiles: {layer, tile, CELLS, flip?, stack?}, or rows like intgrid with tile or [tile,flip] in the legend. tile: id in the tileset of the layer, null erases. flip: 1=X, 2=Y, 3=both. stack:true adds above existing tiles.",
			"- stamp: {layer, from:[tcx,tcy,w,h], at:[cx,cy], stack?}. Copies a block of the tileset, in tileset cells.",
			"- fill: {layer, at:[cx,cy], value|tile}. Flood fill.",
			"- replace: {layer, from, to, rect?}. from and to are IntGrid values, or tile ids (null: empty).",
			"- copy: {from:[cx,cy,w,h], to:[cx,cy], fromLevel?, layers?}. Overwrites the destination cells. Copies entities whose center is in the region.",
			"- move: {from, to, layers?}. Same inside of the level, but the source is emptied and entities keep their iid and refs.",
			"  fill, replace, copy and move read the level as it was before this call.",
			"- add_entity: {entity, cell:[cx,cy] | x,y | CELLS | points:[[x,y],...], width?, height?, fields?, layer?, as?}. Use one operation for all the entities having the same fields. Cells place them like a snapped click. `as` names a single entity: its iid is returned, and entity ref fields of the same call can use \"$name\".",
			"- set_entity: {iid | iids:[], cell | x,y, width?, height?, fields?}. Only what is given changes.",
			"- remove_entity: {iid | iids:[]}",
			"- remove_entities: {entity?, layer?, rect?, except?:[identifiers or iids]}. At least one of entity, layer, rect.",
			"fields: {FieldName: value}. Arrays for array fields, \"#rrggbb\" for colors, [cx,cy] for points, [x,y,w,h] px for tiles, target iid for entity refs, null for default.",
			"If it's refused, send `fix` alone instead of all operations again.",
		].join("\n"),
			{
				level: LEVEL,
				ops: { type:"array", items:{
					type: "object",
					properties: { op:{ type:"string", "enum":["intgrid","tiles","stamp","fill","replace","copy","move","remove_entities","add_entity","set_entity","remove_entity"] } },
					required: ["op"],
				} },
				fix: { type:"object", description:"After a refused edit: {\"operation number\": corrected operation, or null to drop it}. The other operations are reused." },
				view: { type:"boolean", description:"Also return a picture of the edited area" },
			}
		),
		def("create_level", false,
			"Create an empty level. Everything is in pixels. worldX and worldY are required in Free and GridVania worlds, and ignored in linear ones, where it's added at the end.",
			{
				identifier: { type:"string" },
				width: { type:"integer" },
				height: { type:"integer" },
				worldX: { type:"integer" },
				worldY: { type:"integer" },
				depth: { type:"integer" },
				world: { type:"string", description:"Default: current one" },
			},
			["identifier", "width", "height"]
		),
		def("resize_level", false,
			"Resize a level, in pixels. Refused if it would overlap another level or cut entities off. Added cells are empty.",
			{
				level: LEVEL,
				width: { type:"integer" },
				height: { type:"integer" },
				keep: { type:"string", "enum":["top-left","top-right","bottom-left","bottom-right"], description:"Corner that stays in place. Default: top-left, which doesn't change cell coordinates." },
			}
		),
		def("rename_level", false,
			"Change the identifier of a level. References to its entities are kept.",
			{ level:LEVEL, identifier:{ type:"string" } },
			["level", "identifier"]
		),
		def("duplicate_level", false,
			"Copy a level with all its content. Refs to entities of other levels are cleared. World position is in pixels, and required in Free and GridVania worlds.",
			{
				level: LEVEL,
				identifier: { type:"string" },
				worldX: { type:"integer" },
				worldY: { type:"integer" },
				depth: { type:"integer" },
			},
			["level", "identifier"]
		),
		def("move_level", false,
			"Move a level in a Free or GridVania world, in pixels. Refused if it would overlap another level.",
			{
				level: LEVEL,
				worldX: { type:"integer" },
				worldY: { type:"integer" },
				depth: { type:"integer" },
			},
			["level"]
		),
		def("set_level", false,
			"Set the custom fields or the background color of a level. Same format of values as `edit`. `undo` doesn't cover it.",
			{
				level: LEVEL,
				fields: { type:"object" },
				bgColor: { type:["string","null"], description:"#rrggbb, or null for the project default" },
			},
			["level"]
		),
		def("find_entities", true,
			"Search placed entities, by level.",
			{
				entity: { type:"string", description:"Words that must all be in the identifier or tags" },
				level: { type:"string", description:"Default: all levels" },
				field: { type:"string", description:"Only entities having this field" },
				value: { description:"With field: only this value. null finds empty fields." },
				refersTo: { type:"string", description:"Only entities having a ref to this iid" },
				limit: { type:"integer", description:"Default: 100" },
				iids: IIDS,
			}
		),
		def("find_cells", true,
			"Search where an IntGrid value or a tile is used, in all levels.",
			{
				layer: { type:"string" },
				value: { description:"IntGrid value (identifier or number), or tile id" },
				level: { type:"string", description:"Default: all levels" },
			},
			["layer", "value"]
		),
		def("check_project", true,
			"List problems: invalid fields, lost or empty entity refs, out of bounds entities, stacked identical entities, overlapping levels, missing images.",
			{ level:{ type:"string", description:"Default: all levels" } }
		),
		def("entity_pictures", true,
			"Contact sheet of entity sprites with their identifiers.",
			{
				query: { type:"string", description:"Same as find_defs, and | separates alternatives: \"bench | pew\"" },
				entities: { type:"array", items:{ type:"string" }, description:"Exact identifiers, instead of query" },
				page: { type:"integer", description:"From 0, 56 entities per page" },
			}
		),
		def("tileset_picture", true,
			"Picture of a tileset with cell coordinates. Tile id = cx + cy * cells per row.",
			{
				tileset: { type:"string" },
				region: { type:"array", items:{ type:"integer" }, description:"[tcx,tcy,w,h] in tileset cells. Default: all" },
				size: SIZE,
			},
			["tileset"]
		),
		def("world_picture", true,
			"Picture of all levels of a world at their position.",
			{
				world: { type:"string", description:"Default: current one" },
				depth: { type:"integer", description:"Default: 0" },
				region: { type:"array", items:{ type:"integer" }, description:"[x,y,w,h] in world pixels. Default: all levels" },
				size: SIZE,
			}
		),
		def("read_def", true,
			"Properties of a definition. `unset` lists those that are empty or false. Rules of a rule_group are without their default values, and set_def accepts them like that.",
			{
				kind: { type:"string", "enum":["entity","field","layer","tileset","enum","rule_group"] },
				identifier: { type:"string" },
				parent: { type:"string", description:"Entity of a field (omit it for level fields), or layer of a rule_group" },
			},
			["kind", "identifier"]
		),
		def("set_def", false, [
			"Create or change a definition. `props` has the same properties as read_def, and only what is given changes. `undo` doesn't cover definitions, and history of levels can be reset. Specific properties:",
			"- entity: tileset + tile:[x,y,w,h] px sets the sprite.",
			"- field: type (only with create) is Int, Float, Bool, String, Text, Color, Point, Path, Tile, EntityRef or Enum.EnumIdentifier. isArray (only with create), default, refEntity:only accept refs to this entity.",
			"- layer: type (only with create) is IntGrid, Entities, Tiles or AutoLayer. tileset, source:IntGrid layer of an AutoLayer, index:0 is the top one, intGridValues:[{value?,identifier?,color?}] adds or updates values.",
			"- tileset: image:path, tags, and with create: tileGridSize, padding, spacing.",
			"- enum: addValues:[], renameValues:{old:new}, tags.",
			"- rule_group: name, active, isOptional, index, rules. rules replaces all of them, keep the uid of existing ones. A rule needs size (odd), pattern (size*size values, row by row: 0 anything, 5 requires value 5, -5 forbids it, 1000001 requires any value) and tileRectsIds ([[tileId],...]: one is picked randomly). Tiles are updated in all levels.",
		].join("\n"),
			{
				kind: { type:"string", "enum":["entity","field","layer","tileset","enum","rule_group"] },
				identifier: { type:"string", description:"Existing one, or the new one with create" },
				parent: { type:"string", description:"Entity of a field (omit it for level fields), or layer of a rule_group" },
				create: { type:"boolean" },
				props: { type:"object" },
			},
			["kind", "identifier"]
		),
		def("delete_def", false,
			"Delete a definition. Refused if it's used, unless force is true. `undo` can't restore it: only use it when asked.",
			{
				kind: { type:"string", "enum":["entity","field","layer","tileset","enum","enum_value","intgrid_value","rule_group"] },
				identifier: { type:["string","integer"] },
				parent: { type:"string", description:"Entity of a field (omit it for level fields), enum of an enum_value, layer of an intgrid_value or rule_group" },
				force: { type:"boolean" },
			},
			["kind", "identifier"],
			true
		),
		def("delete_level", false,
			"Delete a level and clear the entity refs pointing into it. `undo` can't restore it: only use it when asked.",
			{ level:LEVEL },
			["level"],
			true
		),
		def("undo", false,
			"Undo your last `edit`, `resize_level`, `move_level` or `rename_level` in a level. Fails if the user changed this level since.",
			{ level:LEVEL }
		),
		def("redo", false,
			"Redo what you just undid in a level. Fails if anything changed in it since.",
			{ level:LEVEL }
		),
		def("save", false,
			"Save the project to disk, including unsaved changes made by the user.",
			{}
		),
		def("show", false,
			"Move the view of the user to a level, a cell or an entity, which is also selected. It interrupts them: only use it when asked.",
			{
				level: LEVEL,
				cell: { type:"array", items:{ type:"integer" }, minItems:2, maxItems:2 },
				iid: { type:"string", description:"Entity iid" },
			}
		),
	];



	public function call(name:String, args:Dynamic, done:ToolCallback) {
		function _fail(msg:String) done([text(msg)], true);

		function _run(cb:Void->Array<Dynamic>) {
			var out = try cb() catch(e:Dynamic) {
				App.LOG.warning("Agent error: "+e);
				_fail(Std.string(e));
				return;
			}
			done(out, false);
		}

		if( !Editor.exists() ) {
			_fail("No project is opened in LDtk. Ask the user to open one.");
			return;
		}

		switch name {
			case "status": _run( ()->[ json(getStatus(args.brief==true)) ] );
			case "find_defs": _run( ()->[ json(findDefs(args)) ] );
			case "read_level": _run( ()->[ json(readLevel(args)) ] );
			case "screenshot": _run( ()->[ screenshot(args) ] );
			case "edit": whenReady( _run.bind(()->edit(args)), _fail );
			case "create_level": whenReady( _run.bind(()->[ json(createLevel(args)) ]), _fail );
			case "resize_level": whenReady( _run.bind(()->[ json(resizeLevel(args)) ]), _fail );
			case "rename_level": whenReady( _run.bind(()->[ json(renameLevel(args)) ]), _fail );
			case "delete_level": whenReady( _run.bind(()->[ json(deleteLevel(args)) ]), _fail );
			case "duplicate_level": whenReady( _run.bind(()->[ json(duplicateLevel(args)) ]), _fail );
			case "move_level": whenReady( _run.bind(()->[ json(moveLevel(args)) ]), _fail );
			case "set_level": whenReady( _run.bind(()->[ json(setLevel(args)) ]), _fail );
			case "find_entities": _run( ()->[ json(findEntities(args)) ] );
			case "find_cells": _run( ()->[ json(findCells(args)) ] );
			case "check_project": _run( ()->[ json(checkProject(args)) ] );
			case "entity_pictures": _run( ()->entityPictures(args) );
			case "tileset_picture": _run( ()->tilesetPicture(args) );
			case "world_picture": _run( ()->[ worldPicture(args) ] );
			case "read_def": _run( ()->[ json(defTools.read(args)) ] );
			case "set_def": whenReady( _run.bind(()->[ json(defTools.set(args)) ]), _fail );
			case "delete_def": whenReady( _run.bind(()->[ json(defTools.delete(args)) ]), _fail );
			case "redo": whenReady( _run.bind(()->[ json(redo(args)) ]), _fail );
			case "undo": whenReady( _run.bind(()->[ json(undo(args)) ]), _fail );
			case "show": whenReady( _run.bind(()->[ json(show(args)) ]), _fail );
			case "save": whenReady( save.bind(()->done([text("Saved")], false), _fail), _fail );
			case _: _fail("Unknown tool: "+name);
		}
	}


	/** Wait for the end of the current brush stroke, saving, etc. **/
	function whenReady(cb:Void->Void, onFail:String->Void) {
		var start = haxe.Timer.stamp();
		function _try() {
			if( !Editor.exists() )
				onFail("The project was closed.");
			else if( project.isBackup() )
				onFail("The opened project is a backup, which is read-only.");
			else if( editor.canApplyExternalChanges() )
				cb();
			else if( haxe.Timer.stamp()-start>MAX_WAIT_S )
				onFail("LDtk is busy (the user is drawing, or an operation is in progress). Try again later.");
			else
				js.Node.setTimeout(_try, 15);
		}
		_try();
	}


	static inline function text(s:String) : Dynamic return { type:"text", text:s };

	static function json(v:Dynamic) : Dynamic {
		var s = haxe.Json.stringify(v);
		if( s.length>MAX_TEXT_LENGTH )
			throw 'Result is too large (${s.length} characters): use a smaller region, fewer layers or a more precise query.';
		return text(s);
	}

	static inline function image(png:Buffer) : Dynamic return { type:"image", data:png.toString("base64"), mimeType:"image/png" };



	/*** ARGUMENTS *********************************************/

	function getLevel(args:Dynamic) : data.Level {
		if( args.level==null )
			return editor.curLevel;
		for(w in project.worlds)
		for(l in w.levels)
			if( l.identifier==args.level || l.iid==args.level )
				return l;
		throw 'Unknown level "${args.level}"';
	}

	function getLayer(l:data.Level, id:Dynamic) : LayerInstance {
		var ld = id==null ? null : project.defs.getLayerDef(Std.string(id));
		if( ld==null )
			throw 'Unknown layer "$id". Layers: ' + project.defs.layers.map( ld->ld.identifier ).join(", ");
		return l.getLayerInstance(ld);
	}

	static inline function isInt(v:Dynamic) return Std.isOfType(v, Int);

	static function readInts(v:Dynamic, count:Int, name:String) : Array<Int> {
		if( !Std.isOfType(v, Array) || (v:Array<Dynamic>).length!=count )
			throw '"$name" should be an array of $count integers';
		for( e in (v:Array<Dynamic>) )
			if( !isInt(e) )
				throw '"$name" should be an array of $count integers';
		return v;
	}

	function readRegion(l:data.Level, v:Dynamic) : Region {
		var g = project.defaultGridSize;
		var cWid = M.ceil(l.pxWid/g);
		var cHei = M.ceil(l.pxHei/g);
		if( v==null )
			return { cx:0, cy:0, wid:cWid, hei:cHei };

		var r = readInts(v, 4, "region");
		var left = M.imax(0, r[0]);
		var top = M.imax(0, r[1]);
		var right = M.imin(cWid, r[0]+r[2]);
		var bottom = M.imin(cHei, r[1]+r[3]);
		if( right<=left || bottom<=top )
			throw 'Region is outside of ${l.identifier}, which is $cWid x $cHei cells';
		return { cx:left, cy:top, wid:right-left, hei:bottom-top };
	}



	/*** READING ***********************************************/

	function getStatus(brief:Bool) : Dynamic {
		var cam = editor.camera;
		var g = project.defaultGridSize;
		var short = Compact.iidShortener(project);
		var out : Dynamic = {
			project: project.filePath.full,
			unsaved: editor.needSaving,
			gridSize: g,
			user: {
				level: editor.curLevel.identifier,
				layer: editor.curLayerDef==null ? null : editor.curLayerDef.identifier,
				worldView: editor.worldMode,
				visibleRegion: editor.worldMode ? null : [
					M.floor( (cam.levelX - cam.width*0.5/cam.adjustedZoom) / g ),
					M.floor( (cam.levelY - cam.height*0.5/cam.adjustedZoom) / g ),
					M.ceil( cam.width/cam.adjustedZoom / g ),
					M.ceil( cam.height/cam.adjustedZoom / g ),
				],
				selection: editor.selectionTool.getSelectedElements().slice(0,100).map( ge->{
					var out : Dynamic = switch ge {
						case GridCell(li, cx, cy): { layer:li.def.identifier, cell:[cx,cy] };
						case Entity(li, ei): { layer:li.def.identifier, entity:ei.def.identifier, iid:short(ei.iid) };
						case PointField(li, ei, fi, _): { layer:li.def.identifier, entity:ei.def.identifier, iid:short(ei.iid), field:fi.def.identifier };
					}
					return out;
				}),
			},
		}
		if( brief )
			return out;

		out.worlds = {};
		for(w in project.worlds) {
			var levels : Dynamic = {};
			for(l in w.levels) {
				var v = [ M.ceil(l.pxWid/g), M.ceil(l.pxHei/g), l.worldX, l.worldY ];
				if( l.worldDepth!=0 )
					v.push(l.worldDepth);
				Reflect.setField(levels, l.identifier, v);
			}
			Reflect.setField( out.worlds, w.identifier, { layout:Std.string(w.worldLayout), levels:levels } );
		}

		out.layers = {};
		for(ld in project.defs.layers) {
			var type = Std.string(ld.type);
			if( !Reflect.hasField(out.layers,type) )
				Reflect.setField(out.layers, type, {});
			var infos : Array<String> = [];
			if( ld.gridSize!=g )
				infos.push('grid ${ld.gridSize}');
			if( ld.type==IntGrid )
				infos.push( getIntGridValues(ld).map( iv->iv.identifier==null ? Std.string(iv.value) : iv.identifier ).join(", ") );
			var td = ld.tilesetDefUid==null ? null : project.defs.getTilesetDef(ld.tilesetDefUid);
			if( ld.type==Tiles && td!=null )
				infos.push("tileset "+td.identifier);
			Reflect.setField( Reflect.field(out.layers,type), ld.identifier, infos.join("; ") );
		}
		// Rules paint these ones, so names are enough
		var autos = Reflect.field(out.layers, "AutoLayer");
		if( autos!=null )
			Reflect.setField( out.layers, "AutoLayer", Reflect.fields(autos).join(", ") );
		return out;
	}


	static inline function getIntGridValues(ld:data.def.LayerDef) {
		return @:privateAccess ld.intGridValues;
	}


	/** All words should be found, in any of the alternatives separated by a "|" **/
	static function matches(query:Null<String>, id:String, tags:data.Tags) : Bool {
		if( query==null )
			return true;
		var s = ( id + " " + tags.toArray().join(" ") ).toLowerCase();
		for( alt in query.toLowerCase().split("|") ) {
			var words = alt.split(" ").filter( w->w.length>0 );
			if( words.length>0 && words.filter( w->s.indexOf(w)>=0 ).length==words.length )
				return true;
		}
		return StringTools.trim(query)=="";
	}


	function findDefs(args:Dynamic) : Dynamic {
		inline function _match(id:String, tags:data.Tags) return matches(args.query, id, tags);

		var results : Array<{ id:String, v:Dynamic }> = switch (args.kind:String) {
			case "entity":
				[ for(ed in project.defs.entities) if( _match(ed.identifier, ed.tags) ) { id:ed.identifier, v:describeEntityDef(ed) } ];

			case "tileset":
				[ for(td in project.defs.tilesets) if( _match(td.identifier, td.tags) ) {
					var v : Dynamic = { image:td.relPath, cells:[td.cWid, td.cHei], grid:td.tileGridSize };
					if( td.padding!=0 )
						v.padding = td.padding;
					if( td.spacing!=0 )
						v.spacing = td.spacing;
					{ id:td.identifier, v:v };
				}];

			case "enum":
				[ for(ed in project.defs.enums.concat(project.defs.externalEnums)) if( _match(ed.identifier, ed.tags) )
					{ id:ed.identifier, v:( ed.values.map( v->v.id ) : Dynamic ) }
				];

			case _: throw "Unknown kind: "+args.kind;
		}

		var limit = isInt(args.limit) ? args.limit : 40;
		var shown : Dynamic = {};
		for(r in results.slice(0,limit))
			Reflect.setField(shown, r.id, r.v);
		return { count:results.length, results:shown };
	}


	function describeEntityDef(ed:data.def.EntityDef) : Dynamic {
		var out : Dynamic = { size:'${ed.width}x${ed.height}' };
		if( ed.pivotX!=0.5 || ed.pivotY!=1 )
			out.pivot = [ed.pivotX, ed.pivotY];
		if( !ed.tags.isEmpty() )
			out.tags = ed.tags.toArray().join(",");
		if( ed.isResizable() )
			out.resizable = ( ed.resizableX ? "x" : "" ) + ( ed.resizableY ? "y" : "" );
		if( ed.maxCount>0 )
			out.max = ed.maxCount+" "+Std.string(ed.limitScope);
		if( ed.doc!=null )
			out.doc = ed.doc;
		if( ed.fieldDefs.length>0 ) {
			out.fields = {};
			for(fd in ed.fieldDefs)
				Reflect.setField( out.fields, fd.identifier,
					fd.getJsonTypeString()
					+ ( fd.canBeNull ? "?" : "" )
					+ ( fd.isEnum() && fd.getEnumDefinition()!=null ? ": "+fd.getEnumDefinition().values.map( v->v.id ).join("|") : "" )
					+ ( fd.doc!=null ? " - "+fd.doc : "" )
				);
		}
		return out;
	}


	function readLevel(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var region = readRegion(l, args.region);
		var g = project.defaultGridSize;
		var lis : Array<LayerInstance> = args.layers==null ? l.layerInstances : (args.layers:Array<Dynamic>).map( id->getLayer(l,id) );

		var short = Compact.iidShortener(project);
		var layers : Dynamic = {};
		for(li in lis) {
			var left = M.floor( region.cx*g / li.def.gridSize );
			var top = M.floor( region.cy*g / li.def.gridSize );
			var right = M.imin( li.cWid, M.ceil( (region.cx+region.wid)*g / li.def.gridSize ) );
			var bottom = M.imin( li.cHei, M.ceil( (region.cy+region.hei)*g / li.def.gridSize ) );

			switch li.def.type {
				case IntGrid:
					var rows = Compact.rows( left, top, right, bottom,
						(cx,cy)->{
							var v = li.getIntGrid(cx,cy);
							return v==0 ? null : Std.string(v);
						},
						key->{
							var v = Std.parseInt(key);
							var id : Dynamic = li.def.getIntGridValueDef(v).identifier;
							return id==null ? v : id;
						}
					);
					if( rows==null )
						throw "Too many different IntGrid values: use a smaller region";
					if( rows.at!=null || args.layers!=null )
						Reflect.setField(layers, li.def.identifier, rows);

				case Tiles:
					var out = readTiles(li, left, top, right, bottom);
					if( Reflect.fields(out).length>0 || args.layers!=null )
						Reflect.setField(layers, li.def.identifier, out);

				case Entities:
					var x = region.cx*g;
					var y = region.cy*g;
					var all = li.entityInstances.filter( ei->ei.right>x && ei.left<x+region.wid*g && ei.bottom>y && ei.top<y+region.hei*g );
					if( all.length>0 || args.layers!=null )
						Reflect.setField(layers, li.def.identifier, Compact.entities(all, args.iids==false ? null : short));

				case AutoLayer: // generated from IntGrid layers
			}
		}

		var sizes = Reflect.fields(layers).map( id->({ id:id, n:haxe.Json.stringify(Reflect.field(layers,id)).length }) );
		var total = Lambda.fold(sizes, (s,n)->n+s.n, 0);
		if( total>MAX_TEXT_LENGTH-500 )
			throw 'Result is too large (max: $MAX_TEXT_LENGTH characters). Use a smaller region or fewer layers: ' + sizes.map( s->s.id+" "+s.n ).join(", ");
		return { level:l.identifier, region:[region.cx, region.cy, region.wid, region.hei], layers:layers };
	}


	/** Rows or lists of cells, whichever is shorter **/
	function readTiles(li:LayerInstance, left:Int, top:Int, right:Int, bottom:Int) : Dynamic {
		var stacks : Array<Dynamic> = [];
		var lists : Dynamic = {};
		var single = new Map<Int,String>();
		for(cy in top...bottom)
		for(cx in left...right) {
			var all = li.getGridTileStack(cx,cy);
			if( all.length>1 )
				stacks.push( ([cx,cy]:Array<Dynamic>).concat( all.map( t->( t.flips==0 ? t.tileId : [t.tileId,t.flips] : Dynamic ) ) ) );
			else if( all.length==1 ) {
				var key = all[0].flips==0 ? Std.string(all[0].tileId) : all[0].tileId+","+all[0].flips;
				single.set( li.coordId(cx,cy), key );
				if( !Reflect.hasField(lists,key) )
					Reflect.setField(lists, key, []);
				(Reflect.field(lists,key):Array<Dynamic>).push([cx,cy]);
			}
		}

		var out : Dynamic = {};
		if( Reflect.fields(lists).length>0 ) {
			out = Compact.rows( left, top, right, bottom,
				(cx,cy)->single.get( li.coordId(cx,cy) ),
				key->{
					var v = key.split(",").map(Std.parseInt);
					return v.length==1 ? (v[0]:Dynamic) : v;
				},
				(cx,cy)->li.getGridTileStack(cx,cy).length>1
			);
			if( out==null || haxe.Json.stringify(lists).length < haxe.Json.stringify(out).length )
				out = { tiles:lists };
		}
		if( stacks.length>0 )
			out.stacks = stacks;
		return out;
	}


	function readPictureSize(args:Dynamic) : Int {
		return isInt(args.size) ? M.iclamp(args.size, 200, 1568) : LevelPicture.DEFAULT_SIZE;
	}


	function screenshot(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		return image( LevelPicture.render(
			l,
			readRegion(l, args.region),
			args.layers==null ? null : (args.layers:Array<Dynamic>).map( id->getLayer(l,id).layerDefUid ),
			args.grid!=false,
			readPictureSize(args)
		));
	}



	/** All levels, or only `args.level` **/
	function getLevels(args:Dynamic) : Array<data.Level> {
		return args.level!=null ? [ getLevel(args) ] : [ for(w in project.worlds) for(l in w.levels) l ];
	}


	function findEntities(args:Dynamic) : Dynamic {
		var limit = isInt(args.limit) ? args.limit : 100;
		var count = 0;
		var short = Compact.iidShortener(project);
		var levels : Dynamic = {};
		var shown = 0;
		var hasValue = Reflect.hasField(args, "value");
		var target = args.refersTo==null ? null : Compact.findEntity(project, args.refersTo);
		var targetIid = target==null ? args.refersTo : target.iid;
		for(l in getLevels(args)) {
			var found = [];
		for(li in l.layerInstances)
		for(ei in li.entityInstances) {
			if( !matches(args.entity, ei.def.identifier, ei.def.tags) )
				continue;
			var fd = args.field==null ? null : ei.def.getFieldDef( Std.string(args.field) );
			if( args.field!=null && fd==null )
				continue;
			if( fd!=null && hasValue ) {
				var v : Dynamic = Reflect.field(Compact.readFields(ei), fd.identifier);
				var values : Array<Dynamic> = Std.isOfType(v, Array) ? v : [v];
				if( !( args.value==null && values.length==0 ) && !Lambda.exists( values, v->
					haxe.Json.stringify(v)==haxe.Json.stringify(args.value)
					|| fd.type==F_EntityRef && v!=null && args.value!=null && Std.string(args.value).length>=8 && StringTools.startsWith(v, args.value)
				) )
					continue;
			}
			if( args.refersTo!=null ) {
				var found = false;
				for(fi in ei.fieldInstances)
					if( fi.def.type==F_EntityRef )
						for(i in 0...fi.getArrayLength())
							if( fi.getEntityRefIid(i)==targetIid )
								found = true;
				if( !found )
					continue;
			}
			count++;
			if( shown<limit ) {
				shown++;
				found.push(ei);
			}
		}
			if( found.length>0 )
				Reflect.setField(levels, l.identifier, Compact.entities(found, args.iids==false ? null : short));
		}
		return { count:count, shown:shown, levels:levels };
	}


	function findCells(args:Dynamic) : Dynamic {
		var ld = defTools.getLayer(args.layer);
		if( ld.type!=IntGrid && ld.type!=Tiles )
			throw "Only IntGrid and Tiles layers have cells";
		var value : Dynamic = args.value;
		if( ld.type==IntGrid ) {
			var iv = Lambda.find( getIntGridValues(ld), iv->iv.value==args.value || iv.identifier==args.value );
			if( iv==null )
				throw 'Unknown value "${args.value}"';
			value = iv.value;
		}

		var results : Array<Dynamic> = [];
		for(l in getLevels(args)) {
			var li = l.getLayerInstance(ld);
			var count = 0;
			var first = [];
			var left = li.cWid, top = li.cHei, right = 0, bottom = 0;
			for(cy in 0...li.cHei)
			for(cx in 0...li.cWid) {
				var found = ld.type==IntGrid ? li.getIntGrid(cx,cy)==value : li.hasSpecificGridTile(cx,cy,value);
				if( !found )
					continue;
				count++;
				if( first.length<10 )
					first.push([cx,cy]);
				left = M.imin(left,cx);
				top = M.imin(top,cy);
				right = M.imax(right,cx);
				bottom = M.imax(bottom,cy);
			}
			if( count>0 )
				results.push({ level:l.identifier, count:count, bounds:[left, top, right-left+1, bottom-top+1], firstCells:first });
		}
		return { results:results };
	}


	function checkProject(args:Dynamic) : Dynamic {
		var problems : Array<String> = [];
		var short = Compact.iidShortener(project);
		var levels = getLevels(args);
		for(l in levels) {
			var known = new Map<String,Bool>();
			for(li in l.layerInstances)
			for(ei in li.entityInstances) {
				var name = '${l.identifier}: ${ei.def.identifier} ${short(ei.iid)}';
				if( !li.def.isEntityAllowedFromTags(ei) )
					problems.push('$name is not allowed in ${li.def.identifier}, because of its tags');
				if( !ei.def.allowOutOfBounds && ( ei.x<0 || ei.y<0 || ei.x>l.pxWid || ei.y>l.pxHei ) )
					problems.push('$name is out of bounds, at ${ei.x},${ei.y}');
				var pos = [ei.defUid, ei.x, ei.y, li.layerDefUid].join(",");
				if( known.exists(pos) )
					problems.push('$name is stacked on an identical entity, at ${ei.x},${ei.y}');
				known.set(pos, true);
				for(fd in ei.def.fieldDefs) {
					var fi = ei.getFieldInstance(fd, true);
					var err = fi.getFirstErrorInValues(ei);
					if( err!=null )
						problems.push('$name: ${fd.identifier}: $err');
					else if( fd.type==F_EntityRef && ( fi.getArrayLength()==0 || fi.valueIsNull(0) ) )
						problems.push('$name: ${fd.identifier} is an empty ref');
				}
			}
			for(fi in l.fieldInstances) {
				var err = fi.getFirstErrorInValues(null);
				if( err!=null )
					problems.push('${l.identifier}: ${fi.def.identifier}: $err');
			}
			if( l.bgRelPath!=null && !project.isImageLoaded(l.bgRelPath) )
				problems.push('${l.identifier}: missing background image ${l.bgRelPath}');

			switch l._world.worldLayout {
				case Free, GridVania:
					for(ol in l._world.levels)
						if( ol!=l && ( args.level!=null || ol.uid>l.uid ) && ol.worldDepth==l.worldDepth && l.overlaps(ol) )
							problems.push('${l.identifier} overlaps ${ol.identifier}');
				case LinearHorizontal, LinearVertical:
			}
		}
		if( args.level==null )
			for(td in project.defs.tilesets)
				if( td.relPath!=null && !NT.fileExists( project.makeAbsoluteFilePath(td.relPath) ) )
					problems.push('Tileset ${td.identifier}: missing image ${td.relPath}');
		return { count:problems.length, problems:problems.slice(0,100) };
	}


	static inline var PICTURES_PER_PAGE = 56;

	function entityPictures(args:Dynamic) : Array<Dynamic> {
		var all = args.entities==null
			? project.defs.entities.filter( ed->matches(args.query, ed.identifier, ed.tags) )
			: (args.entities:Array<Dynamic>).map( id->{
				var ed = project.defs.getEntityDef( Std.string(id) );
				if( ed==null )
					throw 'Unknown entity "$id"';
				return ed;
			});
		var page = isInt(args.page) ? args.page : 0;
		var shown = all.slice(page*PICTURES_PER_PAGE, (page+1)*PICTURES_PER_PAGE);
		if( page<0 || shown.length==0 )
			throw "No entity found";
		return [
			json({ count:all.length, page:page, pages:M.ceil(all.length/PICTURES_PER_PAGE) }),
			image( Pictures.entities(shown) ),
		];
	}


	function tilesetPicture(args:Dynamic) : Array<Dynamic> {
		var td = defTools.getTileset(args.tileset);
		if( !td.isAtlasLoaded() )
			throw 'The image of ${td.identifier} is missing';
		var r = args.region==null ? [0, 0, td.cWid, td.cHei] : readInts(args.region, 4, "region");
		var left = M.imax(0, r[0]);
		var top = M.imax(0, r[1]);
		var right = M.imin(td.cWid, r[0]+r[2]);
		var bottom = M.imin(td.cHei, r[1]+r[3]);
		if( right<=left || bottom<=top )
			throw 'Region is outside of ${td.identifier}, which is ${td.cWid} x ${td.cHei} cells';
		return [
			json({ tileset:td.identifier, cellsPerRow:td.cWid, rows:td.cHei, gridSize:td.tileGridSize, region:[left, top, right-left, bottom-top] }),
			image( Pictures.tileset(td, { cx:left, cy:top, wid:right-left, hei:bottom-top }, readPictureSize(args)) ),
		];
	}


	function worldPicture(args:Dynamic) : Dynamic {
		var w = getWorld(args.world);
		var depth = isInt(args.depth) ? args.depth : 0;
		var levels = w.levels.filter( l->l.worldDepth==depth );
		if( levels.length==0 )
			throw 'No level at depth $depth';
		var r : Array<Int>;
		if( args.region!=null ) {
			r = readInts(args.region, 4, "region");
			if( r[2]<=0 || r[3]<=0 )
				throw "region is empty";
			levels = levels.filter( l->l.worldX<r[0]+r[2] && l.worldX+l.pxWid>r[0] && l.worldY<r[1]+r[3] && l.worldY+l.pxHei>r[1] );
		}
		else {
			var left = levels[0].worldX, top = levels[0].worldY, right = left, bottom = top;
			for(l in levels) {
				left = M.imin(left, l.worldX);
				top = M.imin(top, l.worldY);
				right = M.imax(right, l.worldX+l.pxWid);
				bottom = M.imax(bottom, l.worldY+l.pxHei);
			}
			r = [left, top, right-left, bottom-top];
		}
		return image( Pictures.world(levels, r[0], r[1], r[2], r[3], readPictureSize(args)) );
	}



	/*** EDITING ***********************************************/

	function edit(args:Dynamic) : Array<Dynamic> {
		var level = getLevel(args);
		var ops : Array<Dynamic> = args.ops;
		if( args.fix!=null ) {
			if( ops!=null )
				throw "Use either ops or fix";
			if( refusedEdit==null )
				throw "There is no refused edit to fix: send ops";
			level = getLevel({ level:refusedEdit.levelIid });
			if( args.level!=null && getLevel(args)!=level )
				throw 'The refused edit was in ${level.identifier}';
			ops = refusedEdit.ops.copy();
			for( k in Reflect.fields(args.fix) ) {
				var i = Std.parseInt(k);
				if( i==null || i<0 || i>=ops.length )
					throw 'fix: there is no operation #$k';
				ops[i] = Reflect.field(args.fix, k);
			}
		}
		if( !Std.isOfType(ops, Array) || ops.length==0 )
			throw "Missing ops";

		// Everything that can fail happens here, while nothing is modified yet
		var e = new LevelEdit(project, level);
		var errors = [];
		for(i in 0...ops.length)
			if( ops[i]!=null ) // dropped by `fix`, which keeps the numbers of the others
				try e.prepare(ops[i])
				catch(err:Dynamic) errors.push('#$i (${ops[i].op}): $err');
		if( errors.length>0 ) {
			refusedEdit = { levelIid:level.iid, ops:ops };
			throw "Nothing was changed. Correct these operations with `fix`:\n" + errors.slice(0,10).join("\n")
				+ ( errors.length>10 ? '\nand ${errors.length-10} more' : "" );
		}
		if( !e.hasChanges() )
			throw "Nothing to change";
		refusedEdit = null;

		var timeline = editor.getOrCreateLevelTimeline(e.level);
		e.apply();
		remember(e.level, timeline.getCurrentState());

		var short = Compact.iidShortener(project);
		var result : Dynamic = { level:e.level.identifier };
		if( e.added.length>0 ) {
			result.added = {};
			for(a in e.added) {
				var id = a.ei.def.identifier;
				var n : Null<Int> = Reflect.field(result.added, id);
				Reflect.setField( result.added, id, n==null ? 1 : n+1 );
				if( a.name!=null ) {
					if( result.iids==null )
						result.iids = {};
					Reflect.setField(result.iids, a.name, short(a.ei.iid));
				}
			}
		}
		var warnings = e.getWarnings(short);
		if( warnings.length>0 )
			result.warnings = warnings;
		var out : Array<Dynamic> = [ json(result) ];

		if( args.view==true && e.bounds!=null ) {
			var g = project.defaultGridSize;
			var pad = 3;
			var left = M.floor(e.bounds.xMin/g) - pad;
			var top = M.floor(e.bounds.yMin/g) - pad;
			var right = M.ceil(e.bounds.xMax/g) + pad;
			var bottom = M.ceil(e.bounds.yMax/g) + pad;
			out.push( image( LevelPicture.render(e.level, readRegion(e.level, [left, top, right-left, bottom-top]), null, true) ) );
		}
		return out;
	}


	function remember(l:data.Level, state:Dynamic) {
		if( !lastAgentStates.exists(l.iid) )
			lastAgentStates.set(l.iid, []);
		var all = lastAgentStates.get(l.iid);
		all.push(state);
		if( all.length>40 ) // more than the history itself
			all.shift();
	}


	function undo(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var states = lastAgentStates.get(l.iid);
		var timeline = editor.getOrCreateLevelTimeline(l);
		if( states==null || !states.contains(timeline.getCurrentState()) )
			throw 'Last change in ${l.identifier} was not made by an agent, or it was already undone. Nothing was changed.';

		timeline.undo();
		editor.ge.onEndOfFrame(); // apply now, because there could be no frame before the next call if the window is hidden
		afterHistoryChange(l.iid);
		redoStates.set(l.iid, timeline.getCurrentState());
		return { undone:l.identifier };
	}


	function redo(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var timeline = editor.getOrCreateLevelTimeline(l);
		var state = redoStates.get(l.iid);
		if( state==null || state!=timeline.getCurrentState() || !timeline.redo() )
			throw 'Nothing to redo in ${l.identifier}';
		editor.ge.onEndOfFrame();
		afterHistoryChange(l.iid);
		redoStates.set(l.iid, timeline.getCurrentState());
		return { redone:l.identifier };
	}

	/** The level object was replaced if its size, position or identifier changed **/
	function afterHistoryChange(iid:String) {
		var l = getLevel({ level:iid });
		if( l==editor.curLevel )
			editor.levelRender.invalidateAll();
		editor.worldRender.invalidateLevelRender(l);
	}


	function getWorld(id:Dynamic) : data.World {
		if( id==null )
			return editor.curWorld;
		for(w in project.worlds)
			if( w.identifier==id )
				return w;
		throw "Unknown world "+id;
	}


	function createLevel(args:Dynamic) : Dynamic {
		var w = getWorld(args.world);

		var id = data.Project.cleanupIdentifier(args.identifier, project.identifierStyle);
		if( id==null || !project.isLevelIdentifierUnique(id) )
			throw 'Invalid or already used identifier: ${args.identifier}';

		var g = project.defaultGridSize;
		if( !isInt(args.width) || !isInt(args.height) || args.width<g || args.height<g || args.width%g!=0 || args.height%g!=0 )
			throw 'width and height should be multiples of $g';

		var isFree = switch w.worldLayout {
			case Free, GridVania: true;
			case LinearHorizontal, LinearVertical: false;
		}
		if( isFree && ( !isInt(args.worldX) || !isInt(args.worldY) ) )
			throw "worldX and worldY are required in this world";
		var x = isFree ? w.snapWorldGridX(args.worldX, false) : 0;
		var y = isFree ? w.snapWorldGridY(args.worldY, false) : 0;
		var depth = isInt(args.depth) ? args.depth : 0;
		if( isFree )
			checkOverlap(w, x, y, args.width, args.height, depth);

		var l = w.createLevel();
		l.identifier = id;
		l.useAutoIdentifier = false;
		l.pxWid = args.width;
		l.pxHei = args.height;
		l.worldX = x;
		l.worldY = y;
		l.worldDepth = depth;
		w.reorganizeWorld();
		editor.ge.emit( LevelAdded(l) );
		return { created:l.identifier, worldPx:[l.worldX, l.worldY] };
	}


	function checkOverlap(w:data.World, x:Int, y:Int, wid:Int, hei:Int, depth:Int, ?ignore:data.Level) {
		for(ol in w.levels)
			if( ol!=ignore && ol.worldDepth==depth && x<ol.worldX+ol.pxWid && x+wid>ol.worldX && y<ol.worldY+ol.pxHei && y+hei>ol.worldY )
				throw 'This would overlap ${ol.identifier}, at ${ol.worldX},${ol.worldY} (${ol.pxWid}x${ol.pxHei} px)';
	}


	function resizeLevel(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var w = l._world;
		var wid : Int = args.width==null ? l.pxWid : args.width;
		var hei : Int = args.height==null ? l.pxHei : args.height;
		var gridX = w.worldLayout==GridVania ? w.worldGridWidth : project.defaultGridSize;
		var gridY = w.worldLayout==GridVania ? w.worldGridHeight : project.defaultGridSize;
		if( !isInt(wid) || !isInt(hei) || wid<gridX || hei<gridY || wid%gridX!=0 || hei%gridY!=0 )
			throw 'width should be a multiple of $gridX, and height a multiple of $gridY';
		if( wid==l.pxWid && hei==l.pxHei )
			throw '${l.identifier} is already $wid x $hei px';

		var isLinear = switch w.worldLayout {
			case Free, GridVania: false;
			case LinearHorizontal, LinearVertical: true;
		}
		var keep = args.keep==null ? "top-left" : args.keep;
		if( !["top-left","top-right","bottom-left","bottom-right"].contains(keep) )
			throw "Unknown corner "+keep;
		var left = keep=="top-right" || keep=="bottom-right" ? l.pxWid-wid : 0;
		var top = keep=="bottom-left" || keep=="bottom-right" ? l.pxHei-hei : 0;

		// Levels that already overlap are only a problem if this one grows
		if( !isLinear && ( wid>l.pxWid || hei>l.pxHei ) )
			checkOverlap(w, l.worldX+left, l.worldY+top, wid, hei, l.worldDepth, l);

		// Level.applyNewBounds() would silently delete them
		var lost = [];
		var short = Compact.iidShortener(project);
		for(li in l.layerInstances)
		for(ei in li.entityInstances)
			if( !ei.def.allowOutOfBounds && ( ei.x<left || ei.y<top || ei.x>=left+wid || ei.y>=top+hei ) )
				lost.push('${ei.def.identifier} ${short(ei.iid)}');
		if( lost.length>0 )
			throw 'Nothing was changed. Move or remove these entities first, they would be out of bounds: ' + lost.join(", ");

		var timeline = editor.getOrCreateLevelTimeline(l);
		var oldNeighbours = l.getNeighboursIids();
		if( !isLinear ) {
			l.worldX += left;
			l.worldY += top;
		}
		l.applyNewBounds(left, top, wid, hei);
		if( l==editor.curLevel )
			editor.selectionTool.clear();
		if( isLinear ) {
			w.reorganizeWorld();
			editor.invalidateAllLevelsCache();
		}
		editor.ge.emit( LevelResized(l) );
		timeline.saveFullLevelState();
		remember(l, timeline.getCurrentState());
		editor.ge.emit( WorldLevelMoved(l, true, oldNeighbours) );
		return { resized:l.identifier, px:[l.pxWid, l.pxHei], cells:[ M.ceil(l.pxWid/project.defaultGridSize), M.ceil(l.pxHei/project.defaultGridSize) ] };
	}


	function renameLevel(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var id = data.Project.cleanupIdentifier(args.identifier, project.identifierStyle);
		if( id==null || !project.isLevelIdentifierUnique(id, l) )
			throw 'Invalid or already used identifier: ${args.identifier}';

		var timeline = editor.getOrCreateLevelTimeline(l);
		var old = l.identifier;
		l.identifier = id;
		l.useAutoIdentifier = false;
		editor.ge.emit( LevelSettingsChanged(l) );
		timeline.saveFullLevelState();
		remember(l, timeline.getCurrentState());
		return { renamed:old, identifier:l.identifier };
	}


	function requireFreeWorld(w:data.World) {
		switch w.worldLayout {
			case Free, GridVania:
			case LinearHorizontal, LinearVertical: throw "Levels have no free position in this world";
		}
	}


	function duplicateLevel(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var w = l._world;
		var id = data.Project.cleanupIdentifier(args.identifier, project.identifierStyle);
		if( id==null || !project.isLevelIdentifierUnique(id) )
			throw 'Invalid or already used identifier: ${args.identifier}';
		var isFree = switch w.worldLayout {
			case Free, GridVania: true;
			case LinearHorizontal, LinearVertical: false;
		}
		var depth = isInt(args.depth) ? args.depth : l.worldDepth;
		var x = 0;
		var y = 0;
		if( isFree ) {
			if( !isInt(args.worldX) || !isInt(args.worldY) )
				throw "worldX and worldY are required in this world";
			x = w.snapWorldGridX(args.worldX, false);
			y = w.snapWorldGridY(args.worldY, false);
			checkOverlap(w, x, y, l.pxWid, l.pxHei, depth);
		}

		var copy = w.duplicateLevel(l);
		copy.identifier = id;
		copy.useAutoIdentifier = false;
		copy.worldX = x;
		copy.worldY = y;
		copy.worldDepth = depth;
		w.reorganizeWorld();
		editor.ge.emit( LevelAdded(copy) );
		return { created:copy.identifier, worldPx:[copy.worldX, copy.worldY] };
	}


	function moveLevel(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var w = l._world;
		requireFreeWorld(w);
		for( k in ["worldX","worldY","depth"] )
			if( Reflect.field(args,k)!=null && !isInt(Reflect.field(args,k)) )
				throw '$k should be an integer';
		var x = args.worldX==null ? l.worldX : w.snapWorldGridX(args.worldX, false);
		var y = args.worldY==null ? l.worldY : w.snapWorldGridY(args.worldY, false);
		var depth = args.depth==null ? l.worldDepth : args.depth;
		checkOverlap(w, x, y, l.pxWid, l.pxHei, depth, l);

		var timeline = editor.getOrCreateLevelTimeline(l);
		var oldNeighbours = l.getNeighboursIids();
		l.worldX = x;
		l.worldY = y;
		l.worldDepth = depth;
		editor.ge.emit( LevelSettingsChanged(l) );
		editor.ge.emit( WorldLevelMoved(l, true, oldNeighbours) );
		timeline.saveFullLevelState();
		remember(l, timeline.getCurrentState());
		return { moved:l.identifier, worldPx:[l.worldX, l.worldY], depth:l.worldDepth };
	}


	function setLevel(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var changes : Array<Void->Void> = [];
		if( Reflect.hasField(args, "bgColor") ) {
			var c : Dynamic = args.bgColor;
			if( c!=null && !~/^#[0-9a-f]{6}$/i.match(Std.string(c)) )
				throw "bgColor should be a color like #ff8800, or null";
			changes.push( ()->@:privateAccess l.bgColor = c==null ? null : dn.legacy.Color.hexToInt(c) );
		}
		if( args.fields!=null ) {
			var e = new LevelEdit(project, l);
			for( id in Reflect.fields(args.fields) ) {
				var fd = Lambda.find( project.defs.levelFields, fd->fd.identifier==id );
				if( fd==null )
					throw 'Unknown level field "$id". Fields: ' + project.defs.levelFields.map( fd->fd.identifier ).join(", ");
				var v : Dynamic = Reflect.field(args.fields, id);
				if( fd.isArray && !Std.isOfType(v, Array) )
					throw '$id should be an array';
				var raws = ( fd.isArray ? (v:Array<Dynamic>) : [v] ).map( v->@:privateAccess e.toRawValue(fd, v) );
				changes.push( ()->{
					var fi = l.getFieldInstance(fd, true);
					fi.clearValue();
					for(i in 0...raws.length) {
						fi.addArrayValue();
						fi.parseValue(i, raws[i]);
					}
					editor.ge.emit( LevelFieldInstanceChanged(l, fi) );
				});
			}
		}
		if( changes.length==0 )
			throw "Nothing to change";
		for(cb in changes)
			cb();
		editor.ge.emit( LevelSettingsChanged(l) );
		editor.getOrCreateLevelTimeline(l).saveFullLevelState();
		return { changed:l.identifier };
	}


	function deleteLevel(args:Dynamic) : Dynamic {
		if( args.level==null )
			throw "Missing level";
		var l = getLevel(args);
		var w = l._world;
		if( w.levels.length==1 )
			throw "The last level of a world can't be deleted";

		// World.removeLevel() clears refs to the deleted entities, but not the JSON cache of the levels having them
		var iids = new Map();
		for(li in l.layerInstances)
		for(ei in li.entityInstances)
			iids.set(ei.iid, true);
		var cleared : Array<Dynamic> = [];
		var short = Compact.iidShortener(project);
		var changedLevels = new Map();
		for(ow in project.worlds)
		for(ol in ow.levels)
			if( ol!=l )
				for(li in ol.layerInstances)
				for(ei in li.entityInstances)
				for(fi in ei.fieldInstances)
					if( fi.def.type==F_EntityRef )
						for(i in 0...fi.getArrayLength())
							if( iids.exists( fi.getEntityRefIid(i) ) ) {
								cleared.push({ level:ol.identifier, iid:short(ei.iid), field:fi.def.identifier });
								changedLevels.set(ol.uid, ol);
							}

		new ui.LastChance( L.t._('Level ::id:: removed', {id:l.identifier}), project );
		if( l==editor.curLevel )
			editor.selectLevel( w.getClosestLevelFrom(l) );
		for(nl in l.getNeighbours())
			editor.invalidateLevelCache(nl);
		w.removeLevel(l);
		w.reorganizeWorld();
		for(ol in changedLevels)
			editor.invalidateLevelCache(ol);
		editor.ge.emit( LevelRemoved(l) );
		return { deleted:l.identifier, clearedRefs:cleared };
	}


	function show(args:Dynamic) : Dynamic {
		var ei = Compact.findEntity(project, args.iid);
		if( args.iid!=null && ei==null )
			throw 'Unknown entity iid "${args.iid}"';
		var l = ei!=null ? ei._li.level : getLevel(args);
		if( l!=editor.curLevel || editor.worldMode )
			editor.selectLevel(l, true);
		if( args.cell!=null ) {
			var c = readInts(args.cell, 2, "cell");
			var g = project.defaultGridSize;
			editor.camera.scrollTo( l.worldX + (c[0]+0.5)*g, l.worldY + (c[1]+0.5)*g );
			editor.levelRender.bleepLevelRectPx(c[0]*g, c[1]*g, g, g, 0xffcc00, 2, 0.4);
		}
		if( ei!=null ) {
			editor.selectionTool.select([ Entity(ei._li, ei) ]);
			editor.camera.scrollTo( l.worldX + (ei.left+ei.right)*0.5, l.worldY + (ei.top+ei.bottom)*0.5 );
			editor.levelRender.bleepLevelRectPx(ei.left, ei.top, ei.width, ei.height, 0xffcc00, 2, 0.4);
		}
		return { viewing:l.identifier };
	}


	function save(done:Void->Void, onFail:String->Void) {
		var finished = false;
		function _finish(cb:Void->Void) {
			if( !finished ) {
				finished = true;
				cb();
			}
		}

		// Some issues are reported to the user with a dialog, and saving might never end
		js.Node.setTimeout( ()->_finish( ()->onFail("Saving did not complete. LDtk is probably showing a message to the user.") ), MAX_SAVE_S*1000 );

		editor.onSave( ()->_finish( ()->{
			if( Editor.exists() && editor.needSaving )
				onFail("Saving failed. LDtk is showing the reason to the user.");
			else
				done();
		}));
	}
}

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
	static inline var MAX_TEXT_LENGTH = 80000;

	var editor(get,never) : Editor; inline function get_editor() return Editor.ME;
	var project(get,never) : data.Project; inline function get_project() return Editor.ME.project;

	/** Last history state written by an agent in each level, to never undo the work of the user **/
	var lastAgentStates : Map<String, Array<Dynamic>> = new Map();

	var defTools = new DefTools();
	/** State of each level after an agent undo, as long as redo is possible **/
	var redoStates : Map<String, Dynamic> = new Map();

	public function new() {}


	public static var INSTRUCTIONS = [
		"Reads and edits the project currently opened in LDtk, live. The user sees every edit as it happens and may be editing at the same time.",
		"Never write the .ldtk file yourself for level edits: use `edit`. Changes are only written to disk by `save`.",
		"Start with `status`. Levels, layers and entities are referenced by identifier. `level` defaults to the level the user is viewing.",
		"Regions and cells are [cx, cy, width, height] in grid cells, with 0,0 at the top-left of the level. Entity x/y are pixels in the level, at the pivot of the entity.",
		"Painting an IntGrid layer re-runs auto-layer rules automatically: never paint tiles that rules already generate.",
		"Look before choosing: `entity_pictures` shows sprites by name, `tileset_picture` shows tile coordinates.",
		"One `edit` call is all-or-nothing and is a single undo step: group related operations. Pass view:true to get a picture of the result, and check it.",
	].join("\n");


	static var LEVEL = { type:"string", description:"Level identifier or iid. Default: level viewed by the user." };
	static var REGION = { type:"array", items:{ type:"integer" }, minItems:4, maxItems:4, description:"[cx, cy, width, height] in cells. Default: whole level." };
	static var LAYERS = { type:"array", items:{ type:"string" }, description:"Only these layers." };

	static inline function def(name:String, readOnly:Bool, description:String, properties:Dynamic, ?required:Array<String>, destructive=false) : Dynamic {
		return {
			name: name,
			description: description,
			inputSchema: { type:"object", properties:properties, required:required==null ? [] : required, additionalProperties:false },
			annotations: { readOnlyHint:readOnly, destructiveHint:destructive, openWorldHint:false },
		}
	}

	public static var DEFINITIONS : Array<Dynamic> = [
		def("status", true,
			"Project overview: levels, layers (with IntGrid values), unsaved state, and what the user is viewing and has selected.",
			{}
		),
		def("find_defs", true,
			"Search definitions. Entities: size, pivot, tags, fields. Tilesets: image path and grid. Enums: values.",
			{
				kind: { type:"string", "enum":["entity","tileset","enum"] },
				query: { type:"string", description:"Words that must all be in the identifier or tags. Default: everything." },
				limit: { type:"integer", description:"Default: 40" },
			},
			["kind"]
		),
		def("read_level", true,
			"Content of a level. IntGrid layers are rows of characters with a legend, in the format `edit` accepts ('.' is empty). Tiles are [cx, cy, tileId, flip], bottom to top.",
			{ level:LEVEL, region:REGION, layers:LAYERS }
		),
		def("screenshot", true,
			"Picture of a level as LDtk renders it, with cell coordinates along the edges.",
			{
				level: LEVEL,
				region: REGION,
				layers: LAYERS,
				grid: { type:"boolean", description:"Draw the grid and coordinates. Default: true" },
			}
		),
		def("edit", false, [
			"Edit one level. Nothing is applied if any operation is invalid. Operations (field `op`):",
			"- intgrid: {layer, value, rect:[cx,cy,w,h]} or {layer, value, cells:[[cx,cy],...]} or {layer, at:[cx,cy], rows:[\"##..\"], legend:{\"#\":\"Wall\"}}. value: identifier or number, 0 erases. In rows, '.' erases and a space leaves the cell untouched.",
			"- tiles: {layer, tile, rect|cells, flip?, stack?}. tile: id in the tileset of the layer, null erases. flip: 1=X, 2=Y, 3=both. stack:true adds above existing tiles.",
			"  intgrid and tiles: add border:true to only paint the outline of a rect.",
			"- stamp: {layer, from:[tcx,tcy,w,h], at:[cx,cy], stack?}. Copies a block of the tileset, in tileset cells.",
			"- fill: {layer, at:[cx,cy], value|tile}. Flood fill of the connected cells having the same content.",
			"- replace: {layer, from, to, rect?}. from and to are IntGrid values, or tile ids (null: empty).",
			"- copy: {from:[cx,cy,w,h], to:[cx,cy], fromLevel?, layers?}. Copies cells and entities, and overwrites the destination cells. Entities whose center is in the region get a new iid.",
			"- move: {from:[cx,cy,w,h], to:[cx,cy], layers?}. Same inside of the level, but the source is emptied and entities keep their iid and refs.",
			"  fill, replace, copy and move read the level as it was before this call.",
			"- add_entity: {entity, cell:[cx,cy] or x,y, width?, height?, fields?, layer?, as?}. `cell` places it like a snapped click. `as` names it, so that entity ref fields of the same call can use \"$name\".",
			"- set_entity: {iid, cell or x,y, width?, height?, fields?}. Only what is given changes.",
			"- remove_entity: {iid}",
			"- remove_entities: {entity?, layer?, rect?:[cx,cy,w,h], except?:[identifiers or iids]}. Removes all matching entities.",
			"fields: {FieldName: value}. Arrays for array fields, \"#rrggbb\" for colors, [cx,cy] for points, [x,y,w,h] px for tiles, target iid for entity refs, null for default.",
		].join("\n"),
			{
				level: LEVEL,
				ops: { type:"array", minItems:1, items:{
					type: "object",
					properties: { op:{ type:"string", "enum":["intgrid","tiles","stamp","fill","replace","copy","move","remove_entities","add_entity","set_entity","remove_entity"] } },
					required: ["op"],
				} },
				view: { type:"boolean", description:"Also return a picture of the edited area. Default: false" },
			},
			["ops"]
		),
		def("create_level", false,
			"Create an empty level. It is added at the end in linear worlds, where worldX/worldY are ignored.",
			{
				identifier: { type:"string" },
				width: { type:"integer", description:"In pixels" },
				height: { type:"integer", description:"In pixels" },
				worldX: { type:"integer", description:"In pixels" },
				worldY: { type:"integer", description:"In pixels" },
				depth: { type:"integer", description:"World depth. Default: 0" },
				world: { type:"string", description:"World identifier. Default: current one" },
			},
			["identifier", "width", "height"]
		),
		def("resize_level", false,
			"Resize a level. Refused if it would overlap another level or cut entities off. Added cells are empty.",
			{
				level: LEVEL,
				width: { type:"integer", description:"In pixels. Default: unchanged" },
				height: { type:"integer", description:"In pixels. Default: unchanged" },
				keep: { type:"string", "enum":["top-left","top-right","bottom-left","bottom-right"], description:"Corner that stays in place in the world. Default: top-left, so the level grows to the right and bottom, and cell coordinates don't change." },
			}
		),
		def("rename_level", false,
			"Change the identifier of a level. Its iid and the references to its entities are kept.",
			{ level:LEVEL, identifier:{ type:"string" } },
			["level", "identifier"]
		),
		def("duplicate_level", false,
			"Copy a level with all its content. Entities get new iids, and refs to entities of other levels are cleared.",
			{
				level: LEVEL,
				identifier: { type:"string" },
				worldX: { type:"integer", description:"In pixels. Required in Free and GridVania worlds" },
				worldY: { type:"integer", description:"In pixels. Required in Free and GridVania worlds" },
				depth: { type:"integer", description:"Default: same depth" },
			},
			["level", "identifier"]
		),
		def("move_level", false,
			"Move a level in a Free or GridVania world. Refused if it would overlap another level.",
			{
				level: LEVEL,
				worldX: { type:"integer", description:"In pixels. Default: unchanged" },
				worldY: { type:"integer", description:"In pixels. Default: unchanged" },
				depth: { type:"integer", description:"Default: unchanged" },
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
			"Search placed entities in all levels, with their fields.",
			{
				entity: { type:"string", description:"Words that must all be in the identifier or tags" },
				level: { type:"string", description:"Default: all levels" },
				field: { type:"string", description:"Only entities having this field" },
				value: { description:"With field: only this value. null finds empty fields." },
				refersTo: { type:"string", description:"Only entities having a ref to this iid" },
				limit: { type:"integer", description:"Default: 100" },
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
			"Contact sheet of entity sprites with their identifiers, to choose what to place.",
			{
				query: { type:"string", description:"Words that must all be in the identifier or tags. Add | for alternatives: \"bench | pew\"" },
				entities: { type:"array", items:{ type:"string" }, description:"Exact identifiers, instead of query" },
				page: { type:"integer", description:"Starts at 0. There are 56 entities per page." },
			}
		),
		def("tileset_picture", true,
			"Picture of a tileset with cell coordinates. Tile id = cx + cy * cells per row.",
			{
				tileset: { type:"string" },
				region: { type:"array", items:{ type:"integer" }, minItems:4, maxItems:4, description:"[tcx, tcy, width, height] in tileset cells. Default: whole tileset." },
			},
			["tileset"]
		),
		def("world_picture", true,
			"Picture of all levels of a world at their position.",
			{
				world: { type:"string", description:"Default: current one" },
				depth: { type:"integer", description:"Default: 0" },
				region: { type:"array", items:{ type:"integer" }, minItems:4, maxItems:4, description:"[x, y, width, height] in world pixels. Default: all levels." },
			}
		),
		def("read_def", true,
			"All properties of a definition. For a rule_group, that includes its rules.",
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
			case "status": _run( ()->[ json(getStatus()) ] );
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

	function getStatus() : Dynamic {
		var cam = editor.camera;
		var g = project.defaultGridSize;
		return {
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
						case Entity(li, ei): { layer:li.def.identifier, entity:ei.def.identifier, iid:ei.iid };
						case PointField(li, ei, fi, _): { layer:li.def.identifier, entity:ei.def.identifier, iid:ei.iid, field:fi.def.identifier };
					}
					return out;
				}),
			},
			worlds: project.worlds.map( w->{
				identifier: w.identifier,
				layout: Std.string(w.worldLayout),
				levels: w.levels.map( l->{
					identifier: l.identifier,
					cells: [ M.ceil(l.pxWid/g), M.ceil(l.pxHei/g) ],
					worldPx: [ l.worldX, l.worldY ],
					depth: l.worldDepth,
				}),
			}),
			layers: project.defs.layers.map( ld->{
				var out : Dynamic = { identifier:ld.identifier, type:Std.string(ld.type) };
				if( ld.gridSize!=g )
					out.gridSize = ld.gridSize;
				if( ld.type==IntGrid )
					out.values = getIntGridValues(ld).map( iv->iv.value + (iv.identifier==null ? "" : "="+iv.identifier) ).join(", ");
				if( ld.tilesetDefUid!=null && project.defs.getTilesetDef(ld.tilesetDefUid)!=null )
					out.tileset = project.defs.getTilesetDef(ld.tilesetDefUid).identifier;
				if( ld.isAutoLayer() )
					out.rules = true;
				return out;
			}),
		}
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

		var results : Array<Dynamic> = switch (args.kind:String) {
			case "entity":
				[ for(ed in project.defs.entities) if( _match(ed.identifier, ed.tags) ) ed ].map( describeEntityDef );

			case "tileset":
				[ for(td in project.defs.tilesets) if( _match(td.identifier, td.tags) ) td ].map( td->({
					identifier: td.identifier,
					image: td.relPath==null ? null : project.makeAbsoluteFilePath(td.relPath),
					px: [td.pxWid, td.pxHei],
					cells: [td.cWid, td.cHei],
					gridSize: td.tileGridSize,
					padding: td.padding,
					spacing: td.spacing,
				}:Dynamic));

			case "enum":
				[ for(ed in project.defs.enums.concat(project.defs.externalEnums)) if( _match(ed.identifier, ed.tags) ) ed ].map( ed->({
					identifier: ed.identifier,
					values: ed.values.map( v->v.id ),
				}:Dynamic));

			case _: throw "Unknown kind: "+args.kind;
		}

		var limit = isInt(args.limit) ? args.limit : 40;
		return { count:results.length, results:results.slice(0,limit) };
	}


	function describeEntityDef(ed:data.def.EntityDef) : Dynamic {
		var out : Dynamic = {
			identifier: ed.identifier,
			size: [ed.width, ed.height],
			pivot: [ed.pivotX, ed.pivotY],
		}
		if( !ed.tags.isEmpty() )
			out.tags = ed.tags.toArray();
		if( ed.isResizable() )
			out.resizable = ( ed.resizableX ? "x" : "" ) + ( ed.resizableY ? "y" : "" );
		if( ed.maxCount>0 )
			out.max = ed.maxCount+" "+Std.string(ed.limitScope);
		if( ed.doc!=null )
			out.doc = ed.doc;
		if( ed.fieldDefs.length>0 )
			out.fields = ed.fieldDefs.map( fd->{
				var f : Dynamic = { identifier:fd.identifier, type:fd.getJsonTypeString() };
				if( fd.canBeNull )
					f.optional = true;
				if( fd.isEnum() && fd.getEnumDefinition()!=null )
					f.values = fd.getEnumDefinition().values.map( v->v.id );
				if( fd.doc!=null )
					f.doc = fd.doc;
				return f;
			});
		return out;
	}


	static final LEGEND_CHARS = "#abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

	function readLevel(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		var region = readRegion(l, args.region);
		var g = project.defaultGridSize;
		var lis : Array<LayerInstance> = args.layers==null ? l.layerInstances : (args.layers:Array<Dynamic>).map( id->getLayer(l,id) );

		var layers : Array<Dynamic> = [];
		for(li in lis) {
			var left = M.floor( region.cx*g / li.def.gridSize );
			var top = M.floor( region.cy*g / li.def.gridSize );
			var right = M.imin( li.cWid, M.ceil( (region.cx+region.wid)*g / li.def.gridSize ) );
			var bottom = M.imin( li.cHei, M.ceil( (region.cy+region.hei)*g / li.def.gridSize ) );

			switch li.def.type {
				case IntGrid:
					var chars : Map<Int,String> = new Map();
					var legend : Dynamic = {};
					var count = 0;
					var rows = [];
					for(cy in top...bottom) {
						var row = new StringBuf();
						for(cx in left...right) {
							var v = li.getIntGrid(cx,cy);
							if( v!=0 && !chars.exists(v) ) {
								if( count>=LEGEND_CHARS.length )
									throw "Too many different IntGrid values: use a smaller region";
								var c = LEGEND_CHARS.charAt(count++);
								chars.set(v, c);
								var id = li.def.getIntGridValueDef(v).identifier;
								Reflect.setField(legend, c, id==null ? v : id);
							}
							row.add( v==0 ? "." : chars.get(v) );
						}
						rows.push(row.toString());
					}
					if( count>0 || args.layers!=null )
						layers.push({ layer:li.def.identifier, at:[left,top], legend:legend, rows:rows });

				case Tiles:
					var tiles : Array<Array<Int>> = [];
					for(cy in top...bottom)
					for(cx in left...right)
					for(t in li.getGridTileStack(cx,cy))
						tiles.push( t.flips==0 ? [cx,cy,t.tileId] : [cx,cy,t.tileId,t.flips] );
					if( tiles.length>0 || args.layers!=null )
						layers.push({ layer:li.def.identifier, tiles:tiles });

				case Entities:
					var x = region.cx*g;
					var y = region.cy*g;
					var all = li.entityInstances.filter( ei->ei.right>x && ei.left<x+region.wid*g && ei.bottom>y && ei.top<y+region.hei*g );
					if( all.length>0 || args.layers!=null )
						layers.push({ layer:li.def.identifier, entities:all.map(describeEntity) });

				case AutoLayer: // generated from IntGrid layers
			}
		}
		return { level:l.identifier, region:[region.cx, region.cy, region.wid, region.hei], layers:layers };
	}


	function describeEntity(ei:EntityInstance) : Dynamic {
		var out : Dynamic = { entity:ei.def.identifier, iid:ei.iid, x:ei.x, y:ei.y };
		if( ei.customWidth!=null || ei.customHeight!=null )
			out.size = [ei.width, ei.height];

		var fields : Dynamic = {};
		for(fd in ei.def.fieldDefs) {
			var v : Dynamic = ei.getFieldInstance(fd,true).getFullJsonValue();
			if( fd.type==F_EntityRef ) {
				var refs : Array<Dynamic> = fd.isArray ? v : [v];
				var iids = refs.map( r->r==null ? null : r.entityIid );
				v = fd.isArray ? iids : iids[0];
			}
			Reflect.setField(fields, fd.identifier, v);
		}
		if( ei.def.fieldDefs.length>0 )
			out.fields = fields;
		return out;
	}


	function screenshot(args:Dynamic) : Dynamic {
		var l = getLevel(args);
		return image( LevelPicture.render(
			l,
			readRegion(l, args.region),
			args.layers==null ? null : (args.layers:Array<Dynamic>).map( id->getLayer(l,id).layerDefUid ),
			args.grid!=false
		));
	}



	/** All levels, or only `args.level` **/
	function getLevels(args:Dynamic) : Array<data.Level> {
		return args.level!=null ? [ getLevel(args) ] : [ for(w in project.worlds) for(l in w.levels) l ];
	}


	function findEntities(args:Dynamic) : Dynamic {
		var limit = isInt(args.limit) ? args.limit : 100;
		var count = 0;
		var results : Array<Dynamic> = [];
		var hasValue = Reflect.hasField(args, "value");
		for(l in getLevels(args))
		for(li in l.layerInstances)
		for(ei in li.entityInstances) {
			if( !matches(args.entity, ei.def.identifier, ei.def.tags) )
				continue;
			var fd = args.field==null ? null : ei.def.getFieldDef( Std.string(args.field) );
			if( args.field!=null && fd==null )
				continue;
			var out = describeEntity(ei);
			if( fd!=null && hasValue ) {
				var v : Dynamic = Reflect.field(out.fields, fd.identifier);
				var values : Array<Dynamic> = Std.isOfType(v, Array) ? v : [v];
				if( !( args.value==null && values.length==0 ) && !Lambda.exists( values, v->haxe.Json.stringify(v)==haxe.Json.stringify(args.value) ) )
					continue;
			}
			if( args.refersTo!=null ) {
				var found = false;
				for(fi in ei.fieldInstances)
					if( fi.def.type==F_EntityRef )
						for(i in 0...fi.getArrayLength())
							if( fi.getEntityRefIid(i)==args.refersTo )
								found = true;
				if( !found )
					continue;
			}
			count++;
			if( results.length<limit ) {
				out.level = l.identifier;
				results.push(out);
			}
		}
		return { count:count, results:results };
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
				if( first.length<20 )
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
		var levels = getLevels(args);
		for(l in levels) {
			var known = new Map<String,Bool>();
			for(li in l.layerInstances)
			for(ei in li.entityInstances) {
				var name = '${l.identifier}: ${ei.def.identifier} ${ei.iid}';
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
		return { count:problems.length, problems:problems.slice(0,200) };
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
			image( Pictures.tileset(td, { cx:left, cy:top, wid:right-left, hei:bottom-top }) ),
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
		return image( Pictures.world(levels, r[0], r[1], r[2], r[3]) );
	}



	/*** EDITING ***********************************************/

	function edit(args:Dynamic) : Array<Dynamic> {
		var ops : Array<Dynamic> = args.ops;
		if( !Std.isOfType(ops, Array) || ops.length==0 )
			throw "Missing ops";

		// Everything that can fail happens here, while nothing is modified yet
		var e = new LevelEdit(project, getLevel(args));
		for(i in 0...ops.length)
			try e.prepare(ops[i])
			catch(err:Dynamic) throw 'Nothing was changed. Operation #$i (${ops[i].op}): $err';

		var timeline = editor.getOrCreateLevelTimeline(e.level);
		e.apply();
		remember(e.level, timeline.getCurrentState());

		var out : Array<Dynamic> = [ json({
			level: e.level.identifier,
			added: e.added.map( a->{
				var ei : Dynamic = { entity:a.ei.def.identifier, iid:a.ei.iid, x:a.ei.x, y:a.ei.y };
				if( a.name!=null )
					Reflect.setField(ei, "as", a.name);
				return ei;
			}),
			warnings: e.getWarnings(),
		}) ];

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
		return { created:l.identifier, iid:l.iid, worldPx:[l.worldX, l.worldY] };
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
		for(li in l.layerInstances)
		for(ei in li.entityInstances)
			if( !ei.def.allowOutOfBounds && ( ei.x<left || ei.y<top || ei.x>=left+wid || ei.y>=top+hei ) )
				lost.push('${ei.def.identifier} ${ei.iid}');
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
		return { created:copy.identifier, iid:copy.iid, worldPx:[copy.worldX, copy.worldY] };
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
		var fields : Dynamic = {};
		for(fd in project.defs.levelFields)
			Reflect.setField( fields, fd.identifier, l.getFieldInstance(fd,true).getFullJsonValue() );
		return { level:l.identifier, fields:fields };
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
								cleared.push({ level:ol.identifier, iid:ei.iid, field:fi.def.identifier });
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
		var ei = args.iid==null ? null : project.getEntityInstanceByIid(args.iid);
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

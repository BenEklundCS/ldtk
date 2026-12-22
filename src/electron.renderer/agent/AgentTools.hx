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

	public function new() {}


	public static var INSTRUCTIONS = [
		"Reads and edits the project currently opened in LDtk, live. The user sees every edit as it happens and may be editing at the same time.",
		"Never write the .ldtk file yourself for level edits: use `edit`. Changes are only written to disk by `save`.",
		"Start with `status`. Levels, layers and entities are referenced by identifier. `level` defaults to the level the user is viewing.",
		"Regions and cells are [cx, cy, width, height] in grid cells, with 0,0 at the top-left of the level. Entity x/y are pixels in the level, at the pivot of the entity.",
		"Painting an IntGrid layer re-runs auto-layer rules automatically: never paint tiles that rules already generate.",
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
			"- stamp: {layer, from:[tcx,tcy,w,h], at:[cx,cy], stack?}. Copies a block of the tileset, in tileset cells.",
			"- add_entity: {entity, cell:[cx,cy] or x,y, width?, height?, fields?, layer?, as?}. `cell` places it like a snapped click. `as` names it, so that entity ref fields of the same call can use \"$name\".",
			"- set_entity: {iid, cell or x,y, width?, height?, fields?}. Only what is given changes.",
			"- remove_entity: {iid}",
			"fields: {FieldName: value}. Arrays for array fields, \"#rrggbb\" for colors, [cx,cy] for points, [x,y,w,h] px for tiles, target iid for entity refs, null for default.",
		].join("\n"),
			{
				level: LEVEL,
				ops: { type:"array", minItems:1, items:{
					type: "object",
					properties: { op:{ type:"string", "enum":["intgrid","tiles","stamp","add_entity","set_entity","remove_entity"] } },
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
			"Resize a level from its right and bottom edges: existing content keeps its position. Refused if it would overlap another level or cut entities off. Added cells are empty.",
			{
				level: LEVEL,
				width: { type:"integer", description:"In pixels. Default: unchanged" },
				height: { type:"integer", description:"In pixels. Default: unchanged" },
			}
		),
		def("rename_level", false,
			"Change the identifier of a level. Its iid and the references to its entities are kept.",
			{ level:LEVEL, identifier:{ type:"string" } },
			["level", "identifier"]
		),
		def("delete_level", false,
			"Delete a level and clear the entity refs pointing into it. `undo` can't restore it: only use it when asked.",
			{ level:LEVEL },
			["level"],
			true
		),
		def("undo", false,
			"Undo your last `edit`, `resize_level` or `rename_level` in a level. Fails if the user changed this level since.",
			{ level:LEVEL }
		),
		def("save", false,
			"Save the project to disk, including unsaved changes made by the user.",
			{}
		),
		def("show", false,
			"Move the view of the user to a level or a cell. It interrupts them: only use it when asked.",
			{
				level: LEVEL,
				cell: { type:"array", items:{ type:"integer" }, minItems:2, maxItems:2 },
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


	function findDefs(args:Dynamic) : Dynamic {
		var words = args.query==null ? [] : (args.query:String).toLowerCase().split(" ").filter( w->w.length>0 );
		function _match(id:String, tags:data.Tags) {
			var s = ( id + " " + tags.toArray().join(" ") ).toLowerCase();
			for(w in words)
				if( s.indexOf(w)<0 )
					return false;
			return true;
		}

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
		editor.worldRender.invalidateLevelRender( getLevel({ level:l.iid }) );
		return { undone:l.identifier };
	}


	function createLevel(args:Dynamic) : Dynamic {
		var w = editor.curWorld;
		if( args.world!=null ) {
			w = null;
			for(ow in project.worlds)
				if( ow.identifier==args.world )
					w = ow;
			if( w==null )
				throw "Unknown world "+args.world;
		}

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
		// Levels that already overlap are only a problem if this one grows
		if( !isLinear && ( wid>l.pxWid || hei>l.pxHei ) )
			checkOverlap(w, l.worldX, l.worldY, wid, hei, l.worldDepth, l);

		// Level.applyNewBounds() would silently delete them
		var lost = [];
		for(li in l.layerInstances)
		for(ei in li.entityInstances)
			if( !ei.def.allowOutOfBounds && ( ei.x>=wid || ei.y>=hei ) )
				lost.push('${ei.def.identifier} ${ei.iid}');
		if( lost.length>0 )
			throw 'Nothing was changed. Move or remove these entities first, they would be out of bounds: ' + lost.join(", ");

		var timeline = editor.getOrCreateLevelTimeline(l);
		var oldNeighbours = l.getNeighboursIids();
		l.applyNewBounds(0, 0, wid, hei);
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
		var l = getLevel(args);
		if( l!=editor.curLevel || editor.worldMode )
			editor.selectLevel(l, true);
		if( args.cell!=null ) {
			var c = readInts(args.cell, 2, "cell");
			var g = project.defaultGridSize;
			editor.camera.scrollTo( l.worldX + (c[0]+0.5)*g, l.worldY + (c[1]+0.5)*g );
			editor.levelRender.bleepLevelRectPx(c[0]*g, c[1]*g, g, g, 0xffcc00, 2, 0.4);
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

package agent;

import data.inst.EntityInstance;
import data.inst.FieldInstance;
import data.inst.LayerInstance;

/**
	A group of edits in a single level.

	`prepare()` validates an operation without modifying the project, and throws a String if it's invalid.
	`apply()` then runs all of them as one history step, so it must never fail.
**/
class LevelEdit {
	static inline var MAX_CELLS = 500000;

	public var level(default,null) : data.Level;
	public var added(default,null) : Array<{ ei:EntityInstance, name:Null<String> }> = [];
	/** Edited area, in level pixels **/
	public var bounds(default,null) : Null<h2d.col.Bounds>;

	var editor(get,never) : Editor; inline function get_editor() return Editor.ME;
	var project : data.Project;

	var actions : Array<Void->Void> = [];
	/** Run after all actions, when every added entity exists **/
	var fieldActions : Array<Void->Void> = [];
	/** Events are only emitted once everything is up-to-date **/
	var events : Array<GlobalEvent> = [];

	/** <LayerDefUid, edited cells> **/
	var cellBounds : Map<Int, { left:Int, top:Int, right:Int, bottom:Int }> = new Map();
	var changedLayers : Map<Int, LayerInstance> = new Map();
	var named : Map<String, EntityInstance> = new Map();
	var removed : Map<String, Bool> = new Map();
	var changedEntities : Array<EntityInstance> = [];


	public function new(p:data.Project, l:data.Level) {
		project = p;
		level = l;
	}


	public inline function hasChanges() return actions.length>0 || fieldActions.length>0;


	public function prepare(op:Dynamic) {
		switch (op.op:String) {
			case "intgrid": prepareIntGrid(op);
			case "tiles": prepareTiles(op);
			case "stamp": prepareStamp(op);
			case "fill": prepareFill(op);
			case "replace": prepareReplace(op);
			case "copy": prepareCopy(op, false);
			case "move": prepareCopy(op, true);
			case "remove_entities": prepareRemoveEntities(op);
			case "add_entity": prepareAddEntity(op);
			case "set_entity": prepareSetEntity(op);
			case "remove_entity": prepareRemoveEntity(op);
			case _: throw "Unknown op";
		}
	}


	/*** ARGUMENTS *********************************************/

	function getLayer(id:Dynamic, type:ldtk.Json.LayerType) : LayerInstance {
		var ld = id==null ? null : project.defs.getLayerDef(Std.string(id));
		if( ld==null || ld.type!=type )
			throw 'Unknown $type layer "$id". Existing ones: '
				+ project.defs.layers.filter( ld->ld.type==type ).map( ld->ld.identifier ).join(", ");
		return level.getLayerInstance(ld);
	}

	static function readInts(v:Dynamic, count:Int, name:String) : Array<Int> {
		var ok = Std.isOfType(v, Array) && (v:Array<Dynamic>).length==count;
		if( ok )
			for( e in (v:Array<Dynamic>) )
				ok = ok && Std.isOfType(e, Int);
		if( !ok )
			throw '"$name" should be an array of $count integers';
		return v;
	}

	function checkCell(li:LayerInstance, cx:Int, cy:Int) {
		if( !li.isValid(cx,cy) )
			throw 'Cell $cx,$cy is outside of ${level.identifier}: ${li.def.identifier} is ${li.cWid} x ${li.cHei} cells';
	}

	/** Read `rect`, `rects` or `cells` **/
	function readCells(li:LayerInstance, op:Dynamic) : Array<{ cx:Int, cy:Int }> {
		if( op.rects!=null ) {
			if( !Std.isOfType(op.rects, Array) )
				throw '"rects" should be an array of [cx,cy,w,h]';
			var all = [];
			for( r in (op.rects:Array<Dynamic>) )
				all = all.concat( readCells(li, { rect:r, border:op.border }) );
			return all;
		}
		if( op.rect!=null ) {
			var r = readInts(op.rect, 4, "rect");
			if( r[2]<=0 || r[3]<=0 )
				throw "rect is empty";
			checkCell(li, r[0], r[1]);
			checkCell(li, r[0]+r[2]-1, r[1]+r[3]-1);
			return [
				for(cy in r[1]...r[1]+r[3])
				for(cx in r[0]...r[0]+r[2])
				if( op.border!=true || cx==r[0] || cy==r[1] || cx==r[0]+r[2]-1 || cy==r[1]+r[3]-1 )
					{ cx:cx, cy:cy }
			];
		}
		else if( Std.isOfType(op.cells, Array) ) {
			var cells : Array<Dynamic> = op.cells;
			if( cells.length>MAX_CELLS )
				throw "Too many cells";
			return cells.map( c->{
				var c = readInts(c, 2, "cells");
				checkCell(li, c[0], c[1]);
				return { cx:c[0], cy:c[1] };
			});
		}
		else
			throw "Missing rect, rects or cells";
	}

	function markCell(li:LayerInstance, cx:Int, cy:Int) {
		changedLayers.set(li.layerDefUid, li);
		var b = cellBounds.get(li.layerDefUid);
		if( b==null )
			cellBounds.set( li.layerDefUid, { left:cx, top:cy, right:cx, bottom:cy } );
		else {
			b.left = M.imin(b.left, cx);
			b.top = M.imin(b.top, cy);
			b.right = M.imax(b.right, cx);
			b.bottom = M.imax(b.bottom, cy);
		}
	}



	/*** CELLS *************************************************/

	function readIntGridValue(li:LayerInstance, v:Dynamic) : Int {
		if( v==0 )
			return 0;
		var all = @:privateAccess li.def.intGridValues;
		for(iv in all)
			if( v!=null && ( iv.value==v || iv.identifier==v ) )
				return iv.value;
		throw 'Unknown value "$v" in ${li.def.identifier}. Existing ones: ' + all.map( iv->iv.value+(iv.identifier==null?"":"="+iv.identifier) ).join(", ");
	}

	function paintIntGrid(li:LayerInstance, cx:Int, cy:Int, v:Int) {
		markCell(li, cx, cy);
		actions.push( ()->{
			if( v==0 )
				li.removeIntGrid(cx, cy, false);
			else
				li.setIntGrid(cx, cy, v, false);
		});
	}

	function prepareIntGrid(op:Dynamic) {
		var li = getLayer(op.layer, IntGrid);

		if( op.rows==null ) {
			var v = readIntGridValue(li, op.value);
			for( c in readCells(li,op) )
				paintIntGrid(li, c.cx, c.cy, v);
			return;
		}

		readRows( li, op, 0, v->readIntGridValue(li,v), (cx,cy,v)->paintIntGrid(li,cx,cy,v) );
	}


	/** Text rows with a legend: "." is `empty`, and a space leaves the cell untouched **/
	function readRows<T>(li:LayerInstance, op:Dynamic, empty:T, readValue:Dynamic->T, paint:(cx:Int,cy:Int,v:T)->Void) {
		var at = readInts(op.at, 2, "at");
		var values : Map<String,T> = [ "."=>empty ];
		if( op.legend!=null )
			for( k in Reflect.fields(op.legend) ) {
				if( k.length!=1 || k=="." || k==" " )
					throw 'Invalid legend key "$k"';
				values.set( k, readValue( Reflect.field(op.legend,k) ) );
			}
		if( !Std.isOfType(op.rows, Array) )
			throw '"rows" should be an array of strings';
		var rows : Array<String> = op.rows;
		for( dy in 0...rows.length )
		for( dx in 0...rows[dy].length ) {
			var char = rows[dy].charAt(dx);
			if( char==" " )
				continue;
			if( !values.exists(char) )
				throw 'Character "$char" is not in the legend';
			checkCell(li, at[0]+dx, at[1]+dy);
			paint(at[0]+dx, at[1]+dy, values.get(char));
		}
	}


	function requireTileset(li:LayerInstance) : data.def.TilesetDef {
		var td = li.getTilesetDef();
		if( td==null || !td.isAtlasLoaded() )
			throw '${li.def.identifier} has no tileset, or its image is missing';
		return td;
	}

	function paintTile(li:LayerInstance, cx:Int, cy:Int, tileId:Null<Int>, flip:Int, stack:Bool) {
		markCell(li, cx, cy);
		actions.push( ()->li.addGridTile(cx, cy, tileId, flip, stack, false) );
	}

	function prepareTiles(op:Dynamic) {
		var li = getLayer(op.layer, Tiles);
		if( op.rows!=null ) {
			readRows(
				li, op, { id:-1, flip:0 },
				v->{
					var flip = 0;
					if( Std.isOfType(v, Array) ) {
						var pair = readInts(v, 2, "legend");
						v = pair[0];
						flip = pair[1];
						if( flip<0 || flip>3 )
							throw "flip should be 0, 1, 2 or 3";
					}
					return { id:readTileId(li, { tile:v }, "tile"), flip:flip };
				},
				(cx,cy,t)->paintTile(li, cx, cy, t.id<0 ? null : t.id, t.flip, op.stack==true)
			);
			return;
		}
		var tileId : Null<Int> = null;
		if( !Reflect.hasField(op, "tile") )
			throw "Missing tile (use null to erase)";
		if( op.tile!=null ) {
			var td = requireTileset(li);
			if( !Std.isOfType(op.tile, Int) || op.tile<0 || op.tile>=td.cWid*td.cHei )
				throw 'Invalid tile ${op.tile}: ${td.identifier} has ${td.cWid*td.cHei} tiles (${td.cWid} per row)';
			tileId = op.tile;
		}
		var flip : Int = op.flip==null ? 0 : op.flip;
		if( !Std.isOfType(flip, Int) || flip<0 || flip>3 )
			throw "flip should be 0, 1, 2 or 3";

		for( c in readCells(li,op) )
			paintTile(li, c.cx, c.cy, tileId, flip, op.stack==true);
	}

	function prepareStamp(op:Dynamic) {
		var li = getLayer(op.layer, Tiles);
		var td = requireTileset(li);
		var from = readInts(op.from, 4, "from");
		var at = readInts(op.at, 2, "at");
		if( from[0]<0 || from[1]<0 || from[2]<=0 || from[3]<=0 || from[0]+from[2]>td.cWid || from[1]+from[3]>td.cHei )
			throw 'from is outside of ${td.identifier}, which is ${td.cWid} x ${td.cHei} cells';
		checkCell(li, at[0], at[1]);
		checkCell(li, at[0]+from[2]-1, at[1]+from[3]-1);

		for( dy in 0...from[3] )
		for( dx in 0...from[2] )
			paintTile(li, at[0]+dx, at[1]+dy, td.getTileId(from[0]+dx, from[1]+dy), 0, op.stack==true);
	}



	/*** BULK CELLS ********************************************/

	/** Painting callbacks shared by operations accepting both IntGrid values and tiles **/
	function getPainter(op:Dynamic, valueField:String, tileField:String) : { li:LayerInstance, value:Int, get:(cx:Int,cy:Int)->Int, paint:(cx:Int,cy:Int,v:Int)->Void } {
		var ld = op.layer==null ? null : project.defs.getLayerDef(Std.string(op.layer));
		if( ld==null || ld.type!=IntGrid && ld.type!=Tiles )
			throw 'Unknown IntGrid or Tiles layer "${op.layer}"';
		var li = level.getLayerInstance(ld);
		if( ld.type==IntGrid )
			return {
				li: li,
				value: readIntGridValue(li, Reflect.field(op, valueField)),
				get: (cx,cy)->li.getIntGrid(cx,cy),
				paint: (cx,cy,v)->paintIntGrid(li, cx, cy, v),
			}
		else
			return {
				li: li,
				value: readTileId(li, op, tileField),
				get: (cx,cy)->{
					var t = li.getTopMostGridTile(cx,cy);
					return t==null ? -1 : t.tileId;
				},
				paint: (cx,cy,v)->paintTile(li, cx, cy, v<0 ? null : v, 0, false),
			}
	}

	/** -1 is an empty cell **/
	function readTileId(li:LayerInstance, op:Dynamic, field:String) : Int {
		if( !Reflect.hasField(op, field) )
			throw 'Missing $field (null is an empty cell)';
		var v : Dynamic = Reflect.field(op, field);
		if( v==null )
			return -1;
		var td = requireTileset(li);
		if( !Std.isOfType(v, Int) || v<0 || v>=td.cWid*td.cHei )
			throw 'Invalid $field $v: ${td.identifier} has ${td.cWid*td.cHei} tiles';
		return v;
	}

	function prepareFill(op:Dynamic) {
		var p = getPainter(op, "value", "tile");
		var at = readInts(op.at, 2, "at");
		checkCell(p.li, at[0], at[1]);
		var from = p.get(at[0], at[1]);
		var done = new Map<Int,Bool>();
		var pending = [ { cx:at[0], cy:at[1] } ];
		while( pending.length>0 ) {
			var c = pending.pop();
			if( !p.li.isValid(c.cx,c.cy) || done.exists( p.li.coordId(c.cx,c.cy) ) || p.get(c.cx,c.cy)!=from )
				continue;
			done.set( p.li.coordId(c.cx,c.cy), true );
			p.paint(c.cx, c.cy, p.value);
			pending.push({ cx:c.cx-1, cy:c.cy });
			pending.push({ cx:c.cx+1, cy:c.cy });
			pending.push({ cx:c.cx, cy:c.cy-1 });
			pending.push({ cx:c.cx, cy:c.cy+1 });
		}
	}

	function prepareReplace(op:Dynamic) {
		var from = getPainter(op, "from", "from").value;
		var p = getPainter(op, "to", "to");
		var r = op.rect==null ? [0, 0, p.li.cWid, p.li.cHei] : readInts(op.rect, 4, "rect");
		var n = 0;
		for(cy in r[1]...r[1]+r[3])
		for(cx in r[0]...r[0]+r[2])
			if( p.li.isValid(cx,cy) && p.get(cx,cy)==from ) {
				p.paint(cx, cy, p.value);
				n++;
			}
		if( n==0 )
			throw "Nothing to replace";
	}


	/** Source is read now, so it isn't affected by the other operations of the same call **/
	function prepareCopy(op:Dynamic, isMove:Bool) {
		var source = level;
		if( op.fromLevel!=null ) {
			source = null;
			for(w in project.worlds)
			for(l in w.levels)
				if( l.identifier==op.fromLevel || l.iid==op.fromLevel )
					source = l;
			if( source==null )
				throw 'Unknown level "${op.fromLevel}"';
			if( isMove && source!=level )
				throw "move only works inside of a level: use copy";
		}

		var g = project.defaultGridSize;
		var from = readInts(op.from, 4, "from");
		var to = readInts(op.to, 2, "to");
		if( from[2]<=0 || from[3]<=0 || from[0]<0 || from[1]<0 || (from[0]+from[2])*g>source.pxWid || (from[1]+from[3])*g>source.pxHei )
			throw 'from is empty, or outside of ${source.identifier}';
		if( to[0]<0 || to[1]<0 || (to[0]+from[2])*g>level.pxWid || (to[1]+from[3])*g>level.pxHei )
			throw 'The destination is outside of ${level.identifier}';

		var lds = op.layers==null ? project.defs.layers : (op.layers:Array<Dynamic>).map( id->{
			var ld = project.defs.getLayerDef(Std.string(id));
			if( ld==null )
				throw 'Unknown layer "$id"';
			return ld;
		});
		var dx = (to[0]-from[0])*g;
		var dy = (to[1]-from[1])*g;

		var before = actions.length;
		var copies : Array<{ old:EntityInstance, ei:EntityInstance }> = [];
		for(ld in lds) {
			var src = source.getLayerInstance(ld);
			var dst = level.getLayerInstance(ld);
			switch ld.type {
				case AutoLayer:

				case IntGrid, Tiles:
					var lg = ld.gridSize;
					for( v in [from[0], from[1], from[2], from[3], to[0], to[1]] )
						if( v*g % lg != 0 )
							throw '${ld.identifier} has a grid of $lg px: from and to should be aligned with it';
					var left = Std.int(from[0]*g/lg);
					var top = Std.int(from[1]*g/lg);
					var wid = Std.int(from[2]*g/lg);
					var hei = Std.int(from[3]*g/lg);
					var toX = Std.int(to[0]*g/lg);
					var toY = Std.int(to[1]*g/lg);
					var cells = [ for(cy in 0...hei) for(cx in 0...wid) {
						cx: cx,
						cy: cy,
						value: ld.type==IntGrid ? src.getIntGrid(left+cx, top+cy) : 0,
						tiles: ld.type==Tiles ? src.getGridTileStack(left+cx, top+cy).map( t->{ id:t.tileId, flips:t.flips } ) : null,
					}];
					if( isMove )
						for(c in cells)
							if( ld.type==IntGrid )
								paintIntGrid(src, left+c.cx, top+c.cy, 0);
							else
								paintTile(src, left+c.cx, top+c.cy, null, 0, false);
					for(c in cells) {
						if( !dst.isValid(toX+c.cx, toY+c.cy) )
							continue;
						if( ld.type==IntGrid )
							paintIntGrid(dst, toX+c.cx, toY+c.cy, c.value);
						else {
							paintTile(dst, toX+c.cx, toY+c.cy, null, 0, false);
							for(t in c.tiles)
								paintTile(dst, toX+c.cx, toY+c.cy, t.id, t.flips, true);
						}
					}

				case Entities:
					for(ei in src.entityInstances) {
						var mx = (ei.left+ei.right)*0.5;
						var my = (ei.top+ei.bottom)*0.5;
						if( mx<from[0]*g || mx>=(from[0]+from[2])*g || my<from[1]*g || my>=(from[1]+from[3])*g || removed.exists(ei.iid) )
							continue;
						if( isMove )
							moveEntity(ei, dx, dy);
						else
							copies.push({ old:ei, ei:copyEntity(ei, dst, dx, dy) });
					}
			}
		}

		if( actions.length==before )
			throw "There is nothing to copy in this region. An entity is in the region if its center is.";

		// Refs between copied entities target the copies
		var remap = [ for(c in copies) c.old.iid=>c.ei.iid ];
		for(c in copies)
		for(fi in c.ei.fieldInstances)
			if( fi.def.type==F_EntityRef )
				for(i in 0...fi.getArrayLength()) {
					var iid = fi.getEntityRefIid(i);
					if( iid==null )
						continue;
					if( remap.exists(iid) )
						fi.parseValue(i, remap.get(iid));
					else if( fi.def.symmetricalRef )
						fi.parseValue(i, null); // the target only links back to the original
				}
	}


	function shiftPoints(ei:EntityInstance, dx:Int, dy:Int) {
		var lg = ei._li.def.gridSize;
		for(fi in ei.fieldInstances)
			if( fi.def.type==F_Point )
				for(i in 0...fi.getArrayLength()) {
					var pt = fi.getPointGrid(i);
					if( pt!=null )
						fi.parseValue( i, (pt.cx+M.round(dx/lg)) + Const.POINT_SEPARATOR + (pt.cy+M.round(dy/lg)) );
				}
	}

	function moveEntity(ei:EntityInstance, dx:Int, dy:Int) {
		changedEntities.push(ei);
		changedLayers.set(ei._li.layerDefUid, ei._li);
		extendBounds(ei);
		actions.push( ()->{
			ei.x += dx;
			ei.y += dy;
			shiftPoints(ei, dx, dy);
			events.push( EntityInstanceChanged(ei) );
		});
	}

	function copyEntity(old:EntityInstance, li:LayerInstance, dx:Int, dy:Int) : EntityInstance {
		checkMaxCount(old.def, li);
		var ei = EntityInstance.fromJson( project, li, haxe.Json.parse( haxe.Json.stringify( old.toJson(old._li) ) ) );
		ei.iid = project.generateUniqueId_UUID();
		ei.x += dx;
		ei.y += dy;
		shiftPoints(ei, dx, dy);
		pushNewEntity(ei, li, null);
		return ei;
	}


	function prepareRemoveEntities(op:Dynamic) {
		var ed = null;
		if( op.entity!=null ) {
			ed = project.defs.getEntityDef(Std.string(op.entity));
			if( ed==null )
				throw 'Unknown entity "${op.entity}"';
		}
		var onlyLi = op.layer==null ? null : getLayer(op.layer, Entities);
		var g = project.defaultGridSize;
		var r = op.rect==null ? null : readInts(op.rect, 4, "rect");
		if( ed==null && r==null && onlyLi==null )
			throw "Missing entity, layer or rect";

		var except = op.except==null ? [] : (op.except:Array<Dynamic>).map( id->{
			var ei = project.defs.getEntityDef(Std.string(id))!=null ? null : Compact.findEntity(project, id);
			return ei==null ? Std.string(id) : ei.iid;
		});
		var all = [];
		for(li in level.layerInstances)
			if( onlyLi==null || li==onlyLi )
				for(ei in li.entityInstances) {
					var mx = (ei.left+ei.right)*0.5;
					var my = (ei.top+ei.bottom)*0.5;
					if( ( ed==null || ei.defUid==ed.uid ) && !removed.exists(ei.iid)
						&& ( r==null || mx>=r[0]*g && mx<(r[0]+r[2])*g && my>=r[1]*g && my<(r[1]+r[3])*g )
						&& !except.contains(ei.def.identifier) && !except.contains(ei.iid) )
							all.push(ei);
				}
		if( all.length==0 )
			throw "No entity to remove";
		for(ei in all)
			prepareRemoveEntity({ iid:ei.iid });
	}



	/*** ENTITIES **********************************************/

	static function layerAccepts(ld:data.def.LayerDef, ed:data.def.EntityDef) {
		return ld.type==Entities
			&& ( ld.requiredTags.isEmpty() || ed.tags.hasAnyTagFoundIn(ld.requiredTags) )
			&& ( ld.excludedTags.isEmpty() || !ed.tags.hasAnyTagFoundIn(ld.excludedTags) );
	}

	function prepareAddEntity(op:Dynamic) {
		var ed = op.entity==null ? null : project.defs.getEntityDef(Std.string(op.entity));
		if( ed==null )
			throw 'Unknown entity "${op.entity}". Search it with find_defs.';

		// Pick layer
		var li : LayerInstance = null;
		if( op.layer!=null ) {
			li = getLayer(op.layer, Entities);
			if( !layerAccepts(li.def, ed) )
				throw '${li.def.identifier} does not accept ${ed.identifier}, because of its tags';
		}
		else
			for(ld in project.defs.layers)
				if( layerAccepts(ld, ed) ) {
					li = level.getLayerInstance(ld);
					break;
				}
		if( li==null )
			throw "No layer accepts "+ed.identifier;

		var places : Array<Dynamic> =
			op.cells!=null || op.rect!=null || op.rects!=null ? readCells(li,op).map( c->({ cell:[c.cx,c.cy] }:Dynamic) )
			: op.points!=null ? (op.points:Array<Dynamic>).map( p->{ var p = readInts(p,2,"points"); return ({ x:p[0], y:p[1] }:Dynamic); } )
			: [op];
		if( places.length==0 )
			throw "No position given";
		if( places.length>1 && Reflect.field(op,"as")!=null )
			throw "as only works with a single entity";
		for(place in places)
			prepareNewEntity(op, ed, li, place);
	}


	function prepareNewEntity(op:Dynamic, ed:data.def.EntityDef, li:LayerInstance, place:Dynamic) {
		checkMaxCount(ed, li);

		// Not part of the project until it is pushed to the layer
		var ei = new EntityInstance(project, li, ed.uid, project.generateUniqueId_UUID());
		var pos = readPosition(place, ei);
		if( pos==null )
			throw "Missing cell, cells, rect, points, or x and y";
		ei.x = pos.x;
		ei.y = pos.y;
		var size = readSize(op, ei);
		if( size.width!=null )
			ei.customWidth = size.width;
		if( size.height!=null )
			ei.customHeight = size.height;
		for(fd in ed.fieldDefs)
			ei.getFieldInstance(fd, true);

		var name : String = Reflect.field(op, "as");
		if( name!=null ) {
			if( named.exists(name) )
				throw '"$name" is already used by another entity';
			named.set(name, ei);
		}
		prepareFields(ei, op.fields);

		pushNewEntity(ei, li, name);
	}


	function checkMaxCount(ed:data.def.EntityDef, li:LayerInstance) {
		if( ed.maxCount<=0 )
			return;
		var n = 0;
		for( ei in project.getAllEntitiesFromLimitScope(li, ed, ed.limitScope) )
			if( !removed.exists(ei.iid) )
				n++;
		for( a in added )
			if( a.ei.defUid==ed.uid && ( ed.limitScope!=PerLayer || a.ei._li==li ) )
				n++;
		if( n>=ed.maxCount )
			throw 'There can only be ${ed.maxCount} ${ed.identifier} (${ed.limitScope}): move or remove an existing one';
	}


	function pushNewEntity(ei:EntityInstance, li:LayerInstance, name:Null<String>) {
		added.push({ ei:ei, name:name });
		changedEntities.push(ei);
		changedLayers.set(li.layerDefUid, li);
		actions.push( ()->{
			li.entityInstances.push(ei);
			project.registerEntityInstance(ei);
			events.push( EntityInstanceAdded(ei) );
		});
	}


	function getEntity(iid:Dynamic) : EntityInstance {
		var ei = Compact.findEntity(project, iid);
		if( ei==null || removed.exists(ei.iid) )
			throw 'Unknown entity iid "$iid"';
		if( ei._li.level!=level )
			throw 'This entity is in ${ei._li.level.identifier}, not in ${level.identifier}';
		return ei;
	}


	/** Same operation for each of `iids`. Returns false if there is only one. **/
	function eachIid(op:Dynamic, cb:Dynamic->Void) : Bool {
		if( op.iids==null )
			return false;
		if( !Std.isOfType(op.iids, Array) || op.iids.length==0 )
			throw '"iids" should be an array of iids';
		for( iid in (op.iids:Array<Dynamic>) ) {
			var single = Reflect.copy(op);
			Reflect.deleteField(single, "iids");
			single.iid = iid;
			cb(single);
		}
		return true;
	}


	function prepareSetEntity(op:Dynamic) {
		if( op.iids!=null && ( op.cell!=null || op.x!=null || op.y!=null ) )
			throw "A position can only be given with a single iid";
		if( eachIid(op, prepareSetEntity) )
			return;
		var ei = getEntity(op.iid);
		var pos = readPosition(op, ei);
		var size = readSize(op, ei);
		prepareFields(ei, op.fields);
		changedEntities.push(ei);
		changedLayers.set(ei._li.layerDefUid, ei._li);
		extendBounds(ei); // previous position
		actions.push( ()->{
			if( pos!=null ) {
				ei.x = pos.x;
				ei.y = pos.y;
			}
			if( size.width!=null )
				ei.customWidth = size.width;
			if( size.height!=null )
				ei.customHeight = size.height;
			events.push( EntityInstanceChanged(ei) );
		});
	}


	function prepareRemoveEntity(op:Dynamic) {
		if( eachIid(op, prepareRemoveEntity) )
			return;
		var ei = getEntity(op.iid);
		if( changedEntities.contains(ei) )
			throw "This entity is also modified by the same call";
		removed.set(ei.iid, true);
		changedLayers.set(ei._li.layerDefUid, ei._li);
		extendBounds(ei);
		actions.push( ()->{
			// Removing it also clears the fields pointing at it
			for( other in project.getEntityInstancesReferingTo(ei) ) {
				changedLayers.set(other._li.layerDefUid, level.getLayerInstance(other._li.layerDefUid));
				if( other._li.level!=level )
					editor.invalidateLevelCache(other._li.level);
			}
			ei._li.removeEntityInstance(ei);
			events.push( EntityInstanceRemoved(ei) );
		});
	}


	function readPosition(op:Dynamic, ei:EntityInstance) : Null<{ x:Int, y:Int }> {
		var out : { x:Int, y:Int } = null;
		if( op.cell!=null ) {
			var c = readInts(op.cell, 2, "cell");
			checkCell(ei._li, c[0], c[1]);
			var g = ei._li.def.gridSize;
			out = { x:M.round( (c[0]+ei.def.pivotX)*g ), y:M.round( (c[1]+ei.def.pivotY)*g ) };
		}
		else if( op.x!=null || op.y!=null ) {
			if( !Std.isOfType(op.x, Int) || !Std.isOfType(op.y, Int) )
				throw "x and y should both be integers";
			out = { x:op.x, y:op.y };
		}
		if( out!=null && !ei.def.allowOutOfBounds && ( out.x<0 || out.y<0 || out.x>level.pxWid || out.y>level.pxHei ) )
			throw 'Position ${out.x},${out.y} is outside of ${level.identifier} (${level.pxWid} x ${level.pxHei} px)';
		return out;
	}


	function readSize(op:Dynamic, ei:EntityInstance) : { width:Null<Int>, height:Null<Int> } {
		function _check(v:Dynamic, name:String, resizable:Bool, min:Null<Int>, max:Null<Int>) : Null<Int> {
			if( v==null )
				return null;
			if( !resizable )
				throw '$name of ${ei.def.identifier} can not be changed';
			if( !Std.isOfType(v, Int) || v<=0 || min!=null && v<min || max!=null && v>max )
				throw 'Invalid $name';
			return v;
		}
		return {
			width: _check(op.width, "width", ei.def.resizableX, ei.def.minWidth, ei.def.maxWidth),
			height: _check(op.height, "height", ei.def.resizableY, ei.def.minHeight, ei.def.maxHeight),
		}
	}



	/*** FIELDS ************************************************/

	function prepareFields(ei:EntityInstance, fields:Dynamic) {
		if( fields==null )
			return;

		for( id in Reflect.fields(fields) ) {
			var fd = ei.def.getFieldDef(id);
			if( fd==null )
				throw 'Unknown field "$id" in ${ei.def.identifier}. Fields: ' + ei.def.fieldDefs.map( fd->fd.identifier ).join(", ");

			var v : Dynamic = Reflect.field(fields, id);
			if( fd.isArray && !Std.isOfType(v, Array) )
				throw '$id should be an array';
			var values : Array<Dynamic> = fd.isArray ? v : [v];
			if( fd.isArray && ( fd.arrayMinLength!=null && values.length<fd.arrayMinLength || fd.arrayMaxLength!=null && values.length>fd.arrayMaxLength ) )
				throw '$id has an invalid number of values';

			if( fd.type==F_EntityRef )
				prepareRefs(ei, fd, values);
			else {
				var raws = values.map( v->toRawValue(fd, v) );
				fieldActions.push( ()->{
					var fi = ei.getFieldInstance(fd, true);
					fi.clearValue();
					for(i in 0...raws.length) {
						fi.addArrayValue();
						fi.parseValue(i, raws[i]);
					}
					events.push( EntityFieldInstanceChanged(ei, fi) );
				});
			}
		}
	}


	function prepareRefs(ei:EntityInstance, fd:data.def.FieldDef, iids:Array<Dynamic>) {
		var targets = iids.map( iid->{
			if( iid==null )
				return null;
			var ref = Std.string(iid);
			var target = ref.charAt(0)=="$" ? named.get(ref.substr(1)) : Compact.findEntity(project, ref);
			if( target==null || removed.exists(target.iid) )
				throw '${fd.identifier}: unknown entity "$ref"' + ( ref.charAt(0)=="$" ? ". It should be added before being used." : "" );
			if( !fd.acceptsEntityRefTo(ei, target.def, target._li.level) )
				throw '${fd.identifier} can not reference this ${target.def.identifier}';
			return target;
		});

		fieldActions.push( ()->{
			var fi = ei.getFieldInstance(fd, true);

			// Clear previous refs, on both sides
			var olds = [ for(i in 0...fi.getArrayLength()) fi.getEntityRefInstance(i) ];
			if( fd.isArray )
				fi.clearValue();
			else
				fi.parseValue(0, null);
			for(old in olds)
				if( old!=null ) {
					project.unregisterReverseIidRef(ei, old);
					old.tidyLostSymmetricalEntityRefs(fd);
					markOtherEntity(old);
				}

			for(i in 0...targets.length) {
				fi.addArrayValue();
				if( targets[i]!=null ) {
					fi.setEntityRefTo(i, ei, targets[i]);
					if( fd.symmetricalRef )
						markOtherEntity(targets[i]);
				}
			}
			events.push( EntityFieldInstanceChanged(ei, fi) );
		});
	}

	/** Symmetrical refs also modify the other entity, which can be in another layer or level **/
	function markOtherEntity(ei:EntityInstance) {
		if( ei._li.level==level )
			changedLayers.set(ei._li.layerDefUid, ei._li);
		else
			editor.invalidateLevelCache(ei._li.level);
	}


	/** Convert to the format of FieldInstance.parseValue(), which silently ignores invalid values **/
	function toRawValue(fd:data.def.FieldDef, v:Dynamic) : Null<String> {
		if( v==null )
			return null;

		function _invalid(expected:String) : Dynamic {
			throw '${fd.identifier} should be $expected, got ${haxe.Json.stringify(v)}';
		}
		function _checkRange() {
			if( fd.min!=null && v<fd.min || fd.max!=null && v>fd.max )
				_invalid('between ${fd.min} and ${fd.max}');
		}

		return switch fd.type {
			case F_Int:
				if( !Std.isOfType(v, Int) )
					_invalid("an integer");
				_checkRange();
				Std.string(v);

			case F_Float:
				if( !Std.isOfType(v, Float) )
					_invalid("a number");
				_checkRange();
				Std.string(v);

			case F_Bool:
				if( !Std.isOfType(v, Bool) )
					_invalid("true or false");
				Std.string(v);

			case F_String, F_Text, F_Path:
				if( !Std.isOfType(v, String) )
					_invalid("a string");
				v;

			case F_Color:
				if( !Std.isOfType(v, String) || !~/^#[0-9a-f]{6}$/i.match(v) )
					_invalid("a color like #ff8800");
				v;

			case F_Enum(_):
				var ed = fd.getEnumDefinition();
				if( !Std.isOfType(v, String) || !ed.hasValue(v) )
					_invalid( "one of: " + ed.values.map( ev->ev.id ).join(", ") );
				v;

			case F_Point:
				readInts(v, 2, fd.identifier).join(Const.POINT_SEPARATOR);

			case F_Tile:
				readInts(v, 4, fd.identifier).join(",");

			case F_EntityRef:
				throw "Unexpected type"; // see prepareRefs
		}
	}



	/*** APPLY *************************************************/

	public function apply() {
		for(cb in actions)
			cb();
		for(cb in fieldActions)
			cb();

		// Update auto-layers now rather than during next render, because the level might not be the visible one
		for( uid in cellBounds.keys() ) {
			var b = cellBounds.get(uid);
			var source = level.getLayerInstance(uid);
			for( li in level.layerInstances )
				if( li.def.isAutoLayer() && ( li==source || li.def.autoSourceLayerDefUid==uid || li.def.layerUidsPreventingAutoTilingHere.contains(uid) ) ) {
					li.applyAllRulesAt( b.left, b.top, b.right-b.left+1, b.bottom-b.top+1 );
					changedLayers.set(li.layerDefUid, li);
				}
		}

		// Edited area
		var timeline = editor.getOrCreateLevelTimeline(level);
		for( uid in cellBounds.keys() ) {
			var b = cellBounds.get(uid);
			var li = level.getLayerInstance(uid);
			var g = li.def.gridSize;
			extendBoundsRect( b.left*g + li.pxTotalOffsetX, b.top*g + li.pxTotalOffsetY, (b.right-b.left+1)*g, (b.bottom-b.top+1)*g );
			timeline.markGridChange(li, b.left, b.top);
			timeline.markGridChange(li, b.right, b.bottom);
		}
		for( ei in changedEntities ) {
			extendBounds(ei);
			timeline.markEntityChange(ei);
		}

		// Refresh editor
		editor.invalidateLevelCache(level);
		editor.needSaving = true;
		for(e in events)
			editor.ge.emit(e);
		if( level==editor.curLevel && !editor.worldMode ) {
			for(li in changedLayers)
				editor.levelRender.invalidateLayerRender(li);
			if( bounds!=null )
				editor.levelRender.bleepLevelRectPx(bounds.xMin, bounds.yMin, bounds.width, bounds.height, 0x66ccff, 2, 0.5);
		}
		editor.worldRender.invalidateLevelRender(level);
		editor.updateTitle();

		timeline.saveLayerStates([ for(li in changedLayers) li ]);
	}


	function extendBounds(ei:EntityInstance) {
		extendBoundsRect(ei.left, ei.top, ei.width, ei.height);
	}

	function extendBoundsRect(x:Int, y:Int, w:Int, h:Int) {
		if( bounds==null )
			bounds = new h2d.col.Bounds();
		bounds.addPos(x, y);
		bounds.addPos(x+w, y+h);
	}


	/** Entities having the same problem are grouped **/
	public function getWarnings(short:Null<String>->Null<String>) : Array<String> {
		var iids : Map<String, Array<String>> = new Map();
		var order = [];
		for( ei in changedEntities )
		for( fi in ei.fieldInstances ) {
			var err = fi.getFirstErrorInValues(ei);
			if( err==null )
				continue;
			var msg = '${ei.def.identifier}.${fi.def.identifier}: $err';
			if( !iids.exists(msg) ) {
				iids.set(msg, []);
				order.push(msg);
			}
			if( !iids.get(msg).contains(ei.iid) )
				iids.get(msg).push(ei.iid);
		}
		return order.map( msg->{
			var all = iids.get(msg);
			return '$msg (' + all.slice(0,5).map( iid->short(iid) ).join(", ") + ( all.length>5 ? ', and ${all.length-5} more' : "" ) + ")";
		});
	}
}

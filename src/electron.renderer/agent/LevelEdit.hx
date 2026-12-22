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


	public function prepare(op:Dynamic) {
		switch (op.op:String) {
			case "intgrid": prepareIntGrid(op);
			case "tiles": prepareTiles(op);
			case "stamp": prepareStamp(op);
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

	/** Read `rect` or `cells` **/
	function readCells(li:LayerInstance, op:Dynamic) : Array<{ cx:Int, cy:Int }> {
		if( op.rect!=null ) {
			var r = readInts(op.rect, 4, "rect");
			if( r[2]<=0 || r[3]<=0 )
				throw "rect is empty";
			checkCell(li, r[0], r[1]);
			checkCell(li, r[0]+r[2]-1, r[1]+r[3]-1);
			return [ for(cy in r[1]...r[1]+r[3]) for(cx in r[0]...r[0]+r[2]) { cx:cx, cy:cy } ];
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
			throw "Missing rect or cells";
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

		// Text rows
		var at = readInts(op.at, 2, "at");
		var values : Map<String,Int> = [ "."=>0 ];
		if( op.legend!=null )
			for( k in Reflect.fields(op.legend) ) {
				if( k.length!=1 || k=="." || k==" " )
					throw 'Invalid legend key "$k"';
				values.set( k, readIntGridValue(li, Reflect.field(op.legend,k)) );
			}
		var rows : Array<String> = op.rows;
		for( dy in 0...rows.length )
		for( dx in 0...rows[dy].length ) {
			var char = rows[dy].charAt(dx);
			if( char==" " )
				continue;
			if( !values.exists(char) )
				throw 'Character "$char" is not in the legend';
			checkCell(li, at[0]+dx, at[1]+dy);
			paintIntGrid(li, at[0]+dx, at[1]+dy, values.get(char));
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

		// Count limit
		if( ed.maxCount>0 ) {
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

		// Not part of the project until it is pushed to the layer
		var ei = new EntityInstance(project, li, ed.uid, project.generateUniqueId_UUID());
		var pos = readPosition(op, ei);
		if( pos==null )
			throw "Missing cell, or x and y";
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
		var ei = iid==null ? null : project.getEntityInstanceByIid(iid);
		if( ei==null || removed.exists(iid) )
			throw 'Unknown entity iid "$iid"';
		if( ei._li.level!=level )
			throw 'This entity is in ${ei._li.level.identifier}, not in ${level.identifier}';
		return ei;
	}


	function prepareSetEntity(op:Dynamic) {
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
			var target = ref.charAt(0)=="$" ? named.get(ref.substr(1)) : project.getEntityInstanceByIid(ref);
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


	public function getWarnings() : Array<String> {
		var out = [];
		for( ei in changedEntities )
		for( fi in ei.fieldInstances ) {
			var err = fi.getFirstErrorInValues(ei);
			if( err!=null )
				out.push('${ei.def.identifier} ${ei.iid}: field ${fi.def.identifier} has an error: $err');
		}
		return out;
	}
}

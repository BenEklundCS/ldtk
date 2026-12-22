package agent;

import data.def.EntityDef;
import data.def.EnumDef;
import data.def.FieldDef;
import data.def.LayerDef;
import data.def.TilesetDef;

/**
	Reads and edits project definitions.

	Changes go through the JSON of the definition: `set` overwrites some of its values, parses it again, and only
	then replaces the original. So invalid values can't end up in the project, and every property is supported.
**/
@:access(agent.LevelEdit)
class DefTools {
	static var LEVEL_FIELDS = "Level";

	var editor(get,never) : Editor; inline function get_editor() return Editor.ME;
	var project(get,never) : data.Project; inline function get_project() return Editor.ME.project;

	public function new() {}


	/*** LOOKUP ************************************************/

	function getEntity(id:Dynamic) : EntityDef {
		var ed = id==null ? null : project.defs.getEntityDef(Std.string(id));
		if( ed==null )
			throw 'Unknown entity "$id". Search it with find_defs.';
		return ed;
	}

	public function getLayer(id:Dynamic) : LayerDef {
		var ld = id==null ? null : project.defs.getLayerDef(Std.string(id));
		if( ld==null )
			throw 'Unknown layer "$id". Layers: ' + project.defs.layers.map( ld->ld.identifier ).join(", ");
		return ld;
	}

	public function getTileset(id:Dynamic) : TilesetDef {
		var td = id==null ? null : project.defs.getTilesetDef(Std.string(id));
		if( td==null )
			throw 'Unknown tileset "$id". Search it with find_defs.';
		return td;
	}

	function getEnum(id:Dynamic) : EnumDef {
		var ed = id==null ? null : project.defs.getEnumDef(Std.string(id));
		if( ed==null )
			throw 'Unknown enum "$id". Search it with find_defs.';
		return ed;
	}

	function getFields(parent:Dynamic) : Array<FieldDef> {
		return parent==null || parent==LEVEL_FIELDS ? project.defs.levelFields : getEntity(parent).fieldDefs;
	}

	function getField(parent:Dynamic, id:Dynamic) : FieldDef {
		var all = getFields(parent);
		for(fd in all)
			if( fd.identifier==id )
				return fd;
		throw 'Unknown field "$id". Fields: ' + all.map( fd->fd.identifier ).join(", ");
	}

	function getGroup(ld:LayerDef, id:Dynamic) : data.def.AutoLayerRuleGroupDef {
		for(rg in ld.autoRuleGroups)
			if( rg.name==id || rg.uid==id )
				return rg;
		throw 'Unknown rule group "$id" in ${ld.identifier}. Groups: ' + ld.autoRuleGroups.map( rg->rg.name ).join(", ");
	}



	/*** READ **************************************************/

	public function read(args:Dynamic) : Dynamic {
		var id = args.identifier;
		var json : Dynamic = switch (args.kind:String) {
			case "entity": getEntity(id).toJson(project);
			case "field": getField(args.parent, id).toJson();
			case "enum": getEnum(id).toJson(project);

			case "tileset":
				var json : Dynamic = getTileset(id).toJson();
				Reflect.deleteField(json, "cachedPixelData");
				json;

			case "layer":
				var ld = getLayer(id);
				var json : Dynamic = ld.toJson();
				json.autoRuleGroups = ld.autoRuleGroups.map( rg->({ uid:rg.uid, name:rg.name, active:rg.active, optional:rg.isOptional, rules:rg.rules.length }:Dynamic) );
				json;

			case "rule_group":
				var ld = getLayer(args.parent);
				var json : Dynamic = getGroup(ld, id).toJson(ld);
				var rules = (json.rules:Array<Dynamic>).map(compactRule);
				json.rules = [];
				json = Compact.def(json);
				json.rules = rules;
				return json;

			case _: throw "Unknown kind: "+args.kind;
		}
		return Compact.def(json);
	}

	/** Without the properties that completeRule() restores **/
	static function compactRule(rule:Dynamic) : Dynamic {
		var out : Dynamic = {};
		var defaults = getRuleDefaults();
		for(k in Reflect.fields(rule))
			if( k=="size" || Reflect.hasField(defaults,k) && Reflect.field(rule,k)!=Reflect.field(defaults,k) && ( k!="perlinSeed" || rule.perlinActive ) )
				Reflect.setField( out, k, Reflect.field(rule,k) );
		return out;
	}

	static function getRuleDefaults() : Dynamic {
		return {
			uid:null, active:true, size:3, tileRectsIds:[], alpha:1, chance:1, breakOnMatch:true, pattern:[],
			flipX:false, flipY:false, xModulo:1, yModulo:1, xOffset:0, yOffset:0, tileXOffset:0, tileYOffset:0,
			tileRandomXMin:0, tileRandomXMax:0, tileRandomYMin:0, tileRandomYMax:0, checker:"None", tileMode:"Single",
			pivotX:0, pivotY:0, outOfBoundsValue:null, invalidated:false,
			perlinActive:false, perlinSeed:Std.random(9999999), perlinScale:0.2, perlinOctaves:2,
		}
	}



	/*** SET ***************************************************/

	/** Overwrite values of a definition JSON **/
	static function merge(json:Dynamic, props:Dynamic, readOnly:Array<String>) {
		for(k in Reflect.fields(props)) {
			if( !Reflect.hasField(json,k) || readOnly.contains(k) || k=="uid" || k.substr(0,2)=="__" )
				throw 'Unknown or read-only property "$k". Properties: '
					+ Reflect.fields(json).filter( k->!readOnly.contains(k) && k!="uid" && k.substr(0,2)!="__" ).join(", ");
			var v : Dynamic = Reflect.field(props, k);
			if( ( k=="doc" || k=="regex" ) && v!=null )
				v = data.JsonTools.escapeString(v);
			Reflect.setField(json, k, v);
		}
	}

	/** Invalid enum names, etc. are silently replaced with a default value when parsing **/
	static function checkAccepted(result:Dynamic, wanted:Dynamic, props:Dynamic) {
		function _norm(v:Dynamic) : String {
			if( Std.isOfType(v, Array) ) {
				var all = (v:Array<Dynamic>).map( e->haxe.Json.stringify(e).toLowerCase() );
				all.sort( Reflect.compare );
				return all.join(",");
			}
			if( Std.isOfType(v, Float) )
				return Std.string( M.round((v:Float)*1000) );
			return haxe.Json.stringify(v).toLowerCase();
		}
		for(k in Reflect.fields(props)) {
			var got : Dynamic = Reflect.field(result, k);
			if( Type.typeof(got)!=TObject && _norm(got)!=_norm( Reflect.field(wanted, k) ) )
				throw 'Invalid value for "$k": ${haxe.Json.stringify(Reflect.field(props,k))}';
		}
	}

	static function take(props:Dynamic, k:String) : Dynamic {
		var v = Reflect.field(props, k);
		Reflect.deleteField(props, k);
		return v;
	}

	function pickIdentifier(id:Dynamic, isUnique:String->Bool, ?style:ldtk.Json.IdentifierStyle) : String {
		var clean = id==null ? null : data.Project.cleanupIdentifier(Std.string(id), style==null ? project.identifierStyle : style);
		if( clean==null || !isUnique(clean) )
			throw 'Invalid or already used identifier "$id"';
		return clean;
	}


	public function set(args:Dynamic) : Dynamic {
		var props : Dynamic = args.props==null ? {} : Reflect.copy(args.props);
		var create = args.create==true;
		if( args.identifier==null )
			throw "Missing identifier";

		var id = switch (args.kind:String) {
			case "entity": setEntity(args.identifier, create, props);
			case "field": setField(args.parent, args.identifier, create, props);
			case "layer": setLayer(args.identifier, create, props);
			case "tileset": setTileset(args.identifier, create, props);
			case "enum": setEnum(args.identifier, create, props);
			case "rule_group": setRuleGroup(args.parent, args.identifier, create, props);
			case _: throw "Unknown kind: "+args.kind;
		}
		editor.needSaving = true;
		editor.updateTitle();
		return { kind:args.kind, identifier:id, created:create };
	}


	function setEntity(id:Dynamic, create:Bool, props:Dynamic) : String {
		var defs = project.defs;
		var tile = take(props, "tile");
		var tileset = take(props, "tileset");
		if( create )
			pickIdentifier(id, s->defs.isEntityIdentifierUnique(s));
		var old = create ? null : getEntity(id);
		if( !create && props.identifier!=null )
			props.identifier = pickIdentifier(props.identifier, s->defs.isEntityIdentifierUnique(s, old));

		if( create ) {
			old = defs.createEntityDef();
			props.identifier = pickIdentifier(id, s->defs.isEntityIdentifierUnique(s, old));
		}
		try {
			var json : Dynamic = old.toJson(project);
			if( tile!=null ) {
				var td = getTileset(tileset);
				var r = LevelEdit.readInts(tile, 4, "tile");
				if( r[0]<0 || r[1]<0 || r[2]<=0 || r[3]<=0 || r[0]+r[2]>td.pxWid || r[1]+r[3]>td.pxHei )
					throw 'tile is outside of ${td.identifier}, which is ${td.pxWid} x ${td.pxHei} px';
				json.tilesetId = td.uid;
				json.tileRect = { tilesetUid:td.uid, x:r[0], y:r[1], w:r[2], h:r[3] };
				json.renderMode = "Tile";
				if( create ) {
					json.width = r[2];
					json.height = r[3];
					json.fillOpacity = 0.08;
					json.lineOpacity = 0;
				}
			}
			else if( tileset!=null )
				throw "tileset requires tile: [x,y,w,h] in pixels";
			merge(json, props, ["fieldDefs"]);
			if( !(json.width>0) || !(json.height>0) )
				throw "Invalid size";
			var ed = EntityDef.fromJson(project, json);
			checkAccepted(ed.toJson(project), json, props);
			ed.fieldDefs = old.fieldDefs; // keep the same objects
			defs.entities[ defs.entities.indexOf(old) ] = ed;
			project.tidy();
			editor.ge.emit( create ? EntityDefAdded : EntityDefChanged );
			editor.worldRender.invalidateAllLevelRenders();
			return ed.identifier;
		}
		catch(e:Dynamic) {
			if( create && defs.entities.contains(old) )
				defs.removeEntityDef(old);
			throw e;
		}
	}


	function parseFieldType(type:Dynamic) : ldtk.Json.FieldType {
		var s = Std.string(type);
		return switch s {
			case "Int": F_Int;
			case "Float": F_Float;
			case "Bool": F_Bool;
			case "String": F_String;
			case "Text": F_Text;
			case "Color": F_Color;
			case "Point": F_Point;
			case "Path": F_Path;
			case "Tile": F_Tile;
			case "EntityRef": F_EntityRef;
			case _:
				if( s.indexOf("Enum.")==0 )
					F_Enum( getEnum(s.substr(5)).uid );
				else
					throw 'Unknown type "$s": use Int, Float, Bool, String, Text, Color, Point, Path, Tile, EntityRef or Enum.EnumIdentifier';
		}
	}

	function setField(parent:Dynamic, id:Dynamic, create:Bool, props:Dynamic) : String {
		var all = getFields(parent);
		var isLevel = all==project.defs.levelFields;
		var old = create ? null : getField(parent, id);
		function _isUnique(s:String) {
			for(fd in all)
				if( fd!=old && fd.identifier==s )
					return false;
			return true;
		}
		var hasDefault = Reflect.hasField(props, "default");
		var def = take(props, "default");
		var enumRef = take(props, "refEntity");

		if( create ) {
			var type = parseFieldType( take(props, "type") );
			if( isLevel && ( type==F_EntityRef || type==F_Point ) )
				throw "Levels can't have this type of field";
			// FieldDef can only be created by an EntityDef
			old = new EntityDef(project, -1).createFieldDef(project, type, "Field", take(props,"isArray")==true);
			props.identifier = pickIdentifier(id, _isUnique, Free);
		}
		else if( props.identifier!=null )
			props.identifier = pickIdentifier(props.identifier, _isUnique, Free);

		var json : Dynamic = old.toJson();
		if( enumRef!=null ) {
			json.allowedRefs = "OnlySpecificEntity";
			json.allowedRefsEntityUid = getEntity(enumRef).uid;
		}
		merge(json, props, ["type", "isArray", "defaultOverride"]);
		var fd = FieldDef.fromJson(project, json);
		checkAccepted(fd.toJson(), json, props);
		if( hasDefault )
			fd.setDefault( def==null ? null : new LevelEdit(project, editor.curLevel).toRawValue(fd, def) );

		if( create )
			all.push(fd);
		else
			all[ all.indexOf(old) ] = fd;
		project.tidy();
		editor.ge.emit( create ? FieldDefAdded(fd) : FieldDefChanged(fd) );
		editor.worldRender.invalidateAllLevelRenders();
		return fd.identifier;
	}


	function setLayer(id:Dynamic, create:Bool, props:Dynamic) : String {
		var defs = project.defs;
		var type : Dynamic = take(props, "type");
		var tileset = Reflect.hasField(props,"tileset") ? { id:take(props,"tileset") } : null;
		var source = take(props, "source");
		var index = take(props, "index");
		var values : Array<Dynamic> = take(props, "intGridValues");
		if( index!=null && ( !Std.isOfType(index,Int) || index<0 || index>=defs.layers.length+(create?1:0) ) )
			throw "Invalid index";

		var old : LayerDef = null;
		if( create ) {
			var lt : ldtk.Json.LayerType = switch Std.string(type) {
				case "IntGrid": ldtk.Json.LayerType.IntGrid;
				case "Entities": ldtk.Json.LayerType.Entities;
				case "Tiles": ldtk.Json.LayerType.Tiles;
				case "AutoLayer": ldtk.Json.LayerType.AutoLayer;
				case _: throw "type should be IntGrid, Entities, Tiles or AutoLayer";
			}
			var id = pickIdentifier(id, s->defs.isLayerNameUnique(s));
			old = defs.createLayerDef(lt, id);
		}
		else {
			if( type!=null )
				throw "The type of a layer can't be changed";
			old = getLayer(id);
			if( props.gridSize!=null && props.gridSize!=old.gridSize )
				throw "The grid of an existing layer can't be changed here, because its content would have to be converted";
			if( props.identifier!=null )
				props.identifier = pickIdentifier(props.identifier, s->defs.isLayerNameUnique(s, old));
		}

		try {
			var json : Dynamic = old.toJson();
			if( tileset!=null )
				json.tilesetDefUid = tileset.id==null ? null : getTileset(tileset.id).uid;
			if( source!=null ) {
				var src = getLayer(source);
				if( old.type!=AutoLayer || src.type!=IntGrid )
					throw "source should be an IntGrid layer, and is only used by AutoLayer layers";
				json.autoSourceLayerDefUid = src.uid;
			}
			if( values!=null )
				json.intGridValues = mergeIntGridValues(old, json.intGridValues, values, create);
			merge(json, props, ["type", "autoRuleGroups", "tilesetDefUid", "autoSourceLayerDefUid", "intGridValuesGroups"]);

			var ld = LayerDef.fromJson(project, Const.getJsonVersion(), json);
			checkAccepted(ld.toJson(), json, props);
			defs.layers[ defs.layers.indexOf(old) ] = ld;
			if( index!=null && index!=defs.layers.indexOf(ld) ) {
				defs.layers.remove(ld);
				defs.layers.insert(index, ld);
			}
			project.tidy();
			if( create )
				editor.ge.emit( LayerDefAdded );
			else {
				if( index!=null )
					editor.ge.emit( LayerDefSorted );
				if( tileset!=null || source!=null || props.layerUidsPreventingAutoTilingHere!=null )
					refreshRules(ld);
				else
					editor.ge.emit( LayerDefChanged(ld.uid, false) );
			}
			editor.worldRender.invalidateAllLevelRenders();
			return ld.identifier;
		}
		catch(e:Dynamic) {
			if( create && defs.layers.contains(old) )
				defs.removeLayerDef(old);
			throw e;
		}
	}

	/** Update values having a known `value`, and add others **/
	function mergeIntGridValues(ld:LayerDef, olds:Array<Dynamic>, wanted:Array<Dynamic>, replaceAll:Bool) : Array<Dynamic> {
		if( ld.type!=IntGrid )
			throw "Only IntGrid layers have values";
		var all : Array<Dynamic> = replaceAll ? [] : olds.copy();
		for(w in wanted) {
			var cur : Dynamic = null;
			if( w.value!=null )
				for(iv in all)
					if( iv.value==w.value )
						cur = iv;
			if( cur==null ) {
				var next = 1;
				for(iv in all)
					next = M.imax(next, iv.value+1);
				if( w.value!=null && ( !Std.isOfType(w.value,Int) || w.value<=0 ) )
					throw 'Invalid value ${w.value}';
				cur = { value:w.value==null ? next : w.value, identifier:null, color:"#888888", tile:null, groupUid:0 };
				all.push(cur);
			}
			if( w.identifier!=null ) {
				if( !data.Project.isValidIdentifier(w.identifier) )
					throw 'Invalid identifier "${w.identifier}"';
				for(iv in all)
					if( iv!=cur && iv.identifier==w.identifier )
						throw 'Identifier "${w.identifier}" is already used';
				cur.identifier = w.identifier;
			}
			if( w.color!=null ) {
				if( !~/^#[0-9a-f]{6}$/i.match(w.color) )
					throw 'Invalid color "${w.color}"';
				cur.color = w.color;
			}
		}
		if( all.length==0 )
			throw "An IntGrid layer needs at least one value";
		return all;
	}


	function setTileset(id:Dynamic, create:Bool, props:Dynamic) : String {
		var defs = project.defs;
		var image : Dynamic = take(props, "image");
		var tags : Array<String> = take(props, "tags");
		var newId = take(props, "identifier");
		var grid = take(props, "tileGridSize");
		var padding = take(props, "padding");
		var spacing = take(props, "spacing");
		for(k in Reflect.fields(props))
			throw 'Unknown property "$k". Properties: identifier, image, tags, tileGridSize, padding, spacing';
		if( !create && ( grid!=null || padding!=null || spacing!=null ) )
			throw "tileGridSize, padding and spacing can only be set when creating a tileset";
		for( v in [grid, padding, spacing] )
			if( v!=null && ( !Std.isOfType(v,Int) || v<0 ) )
				throw "tileGridSize, padding and spacing should be positive integers";
		if( grid!=null && grid<2 )
			throw "tileGridSize is too small";

		var relPath : String = null;
		if( image!=null ) {
			var path = StringTools.replace(Std.string(image), "\\", "/");
			relPath = dn.FilePath.fromFile(path).isAbsolute() ? project.makeRelativeFilePath(path) : path;
			if( !NT.fileExists( project.makeAbsoluteFilePath(relPath) ) )
				throw 'File not found: $image';
		}

		var td = create ? null : getTileset(id);
		var cleanId = create ? pickIdentifier(id, s->defs.isTilesetIdentifierUnique(s))
			: newId==null ? null : pickIdentifier(newId, s->defs.isTilesetIdentifierUnique(s,td));
		if( create ) {
			td = defs.createTilesetDef();
			td.tileGridSize = grid==null ? project.defaultGridSize : grid;
			if( padding!=null ) td.padding = padding;
			if( spacing!=null ) td.spacing = spacing;
		}
		if( relPath!=null ) {
			var oldRelPath = td.relPath;
			switch td.importAtlasImage(relPath) {
				case FileNotFound, LoadingFailed(_), UnsupportedFileOrigin(_):
					if( create )
						defs.removeTilesetDef(td);
					throw 'This image could not be loaded: $image';
				case _:
			}
			if( oldRelPath!=null )
				editor.watcher.stopWatchingRel(oldRelPath);
			editor.watcher.watchImage(td.relPath);
		}
		if( cleanId!=null )
			td.identifier = cleanId;
		if( tags!=null )
			td.tags.fromArray(tags);
		project.tidy();
		if( create )
			editor.ge.emit( TilesetDefAdded(td) );
		if( relPath!=null )
			editor.ge.emit( TilesetImageLoaded(td, false, true) );
		editor.ge.emit( TilesetDefChanged(td) );
		return td.identifier;
	}


	function setEnum(id:Dynamic, create:Bool, props:Dynamic) : String {
		var defs = project.defs;
		var add : Array<String> = take(props, "addValues");
		var rename : Dynamic = take(props, "renameValues");
		var tags : Array<String> = take(props, "tags");
		var newId = take(props, "identifier");
		for(k in Reflect.fields(props))
			throw 'Unknown property "$k". Properties: identifier, tags, addValues, renameValues. Use delete_def to remove a value.';

		var ed = create ? null : getEnum(id);
		if( ed!=null && ed.isExternal() )
			throw "This enum comes from an external file, and should be edited there";
		var cleanId = create ? pickIdentifier(id, s->defs.isEnumIdentifierUnique(s))
			: newId==null ? null : pickIdentifier(newId, s->defs.isEnumIdentifierUnique(s,ed));

		// Validate before changing anything
		var known = ed==null ? [] : ed.values.map( v->v.id );
		if( rename!=null )
			for(from in Reflect.fields(rename)) {
				if( !known.contains(from) )
					throw 'Unknown value "$from"';
				known.push( pickIdentifier(Reflect.field(rename,from), s->!known.contains(s)) );
				known.remove(from);
			}
		if( add!=null )
			for(v in add)
				known.push( pickIdentifier(v, s->!known.contains(s)) );

		if( create )
			ed = defs.createEnumDef();
		if( cleanId!=null )
			ed.identifier = cleanId;
		if( rename!=null )
			for(from in Reflect.fields(rename))
				ed.renameValue(from, Reflect.field(rename,from));
		if( add!=null )
			for(v in add)
				ed.addValue(v);
		if( tags!=null )
			ed.tags.fromArray(tags);
		project.tidy();
		editor.ge.emit( create ? EnumDefAdded : EnumDefChanged );
		return ed.identifier;
	}



	/*** AUTO-LAYER RULES **************************************/

	/** Update tiles now in all levels, visible or not **/
	function refreshRules(ld:LayerDef) {
		for(w in project.worlds)
		for(l in w.levels)
			l.getLayerInstance(ld).applyAllRules();
		editor.ge.emit( LayerDefChanged(ld.uid, true) );
		editor.levelRender.invalidateAll();
		editor.worldRender.invalidateAllLevelRenders();
	}

	function setRuleGroup(parent:Dynamic, id:Dynamic, create:Bool, props:Dynamic) : String {
		var ld = getLayer(parent);
		if( !ld.isAutoLayer() )
			throw '${ld.identifier} has no rules';
		var rules : Array<Dynamic> = take(props, "rules");
		var index = take(props, "index");
		if( index!=null && ( !Std.isOfType(index,Int) || index<0 ) )
			throw "Invalid index";

		var old = create ? null : getGroup(ld, id);
		var json : Dynamic = old!=null ? old.toJson(ld) : new data.def.AutoLayerRuleGroupDef(-1, Std.string(id)).toJson(ld);
		merge(json, props, ["rules"]);
		if( rules!=null ) {
			var known = old==null ? [] : old.rules.map( r->r.uid );
			json.rules = [ for(i in 0...rules.length) try completeRule(ld, rules[i], known) catch(e:Dynamic) throw 'Rule #$i: $e' ];
		}
		var rg = data.def.AutoLayerRuleGroupDef.fromJson(Const.getJsonVersion(), json);
		checkAccepted(rg.toJson(ld), json, props);
		if( create )
			rg.uid = project.generateUniqueId_int();

		var pos = create ? ld.autoRuleGroups.length : ld.autoRuleGroups.indexOf(old);
		if( !create )
			ld.autoRuleGroups.remove(old);
		ld.autoRuleGroups.insert( index==null ? pos : M.imin(index, ld.autoRuleGroups.length), rg );
		project.tidy();
		refreshRules(ld);
		return rg.name;
	}


	/** Only size, pattern and tileRectsIds are required **/
	function completeRule(ld:LayerDef, given:Dynamic, knownUids:Array<Int>) : Dynamic {
		var td = ld.tilesetDefUid==null ? null : project.defs.getTilesetDef(ld.tilesetDefUid);
		if( td==null )
			throw 'Set the tileset of ${ld.identifier} first';

		var rule = getRuleDefaults();
		for(k in Reflect.fields(given)) {
			if( !Reflect.hasField(rule,k) )
				throw 'unknown property "$k"';
			Reflect.setField(rule, k, Reflect.field(given,k));
		}
		if( rule.uid==null )
			rule.uid = project.generateUniqueId_int();
		else if( !knownUids.contains(rule.uid) )
			throw 'unknown uid ${rule.uid}: remove it to create a rule';
		else
			knownUids.remove(rule.uid);

		if( !Std.isOfType(rule.size,Int) || rule.size<1 || rule.size>Const.MAX_AUTO_PATTERN_SIZE || rule.size%2==0 )
			throw 'size should be odd, up to ${Const.MAX_AUTO_PATTERN_SIZE}';
		var source = ld.type==IntGrid ? ld : ld.autoSourceLd;
		if( source==null )
			throw 'Set the source of ${ld.identifier} first';
		for( v in LevelEdit.readInts(rule.pattern, (rule.size:Int)*(rule.size:Int), "pattern") ) {
			var v = M.iabs(v);
			if( v!=0 && v!=Const.AUTO_LAYER_ANYTHING && !source.hasIntGridValue(v) && !( v>999 && source.hasIntGridGroup(source.resolveIntGridGroupUidFromRuleValue(v)) ) )
				throw 'pattern has an unknown value $v';
		}
		if( !Std.isOfType(rule.tileRectsIds, Array) || rule.tileRectsIds.length==0 )
			throw "tileRectsIds should be an array of tile id arrays, such as [[12],[13]]";
		for( rect in (rule.tileRectsIds:Array<Dynamic>) ) {
			if( !Std.isOfType(rect, Array) || rect.length==0 )
				throw "tileRectsIds should be an array of tile id arrays, such as [[12],[13]]";
			for( tid in (rect:Array<Dynamic>) )
				if( !Std.isOfType(tid,Int) || tid<0 || tid>=td.cWid*td.cHei )
					throw 'invalid tile id $tid in ${td.identifier}';
		}
		if( rule.tileMode!="Single" && rule.tileMode!="Stamp" )
			throw "tileMode should be Single or Stamp";
		if( !["None","Horizontal","Vertical"].contains(rule.checker) )
			throw "checker should be None, Horizontal or Vertical";
		return rule;
	}



	/*** DELETE ************************************************/

	public function delete(args:Dynamic) : Dynamic {
		var id = args.identifier;
		if( id==null )
			throw "Missing identifier";
		function _checkUse(isUsed:Bool) {
			if( isUsed && args.force!=true )
				throw '$id is used in the project, and what uses it would lose it. Nothing was changed: pass force:true to delete it anyway.';
			new ui.LastChance( L.untranslated('${args.kind} $id deleted'), project );
		}

		switch (args.kind:String) {
			case "entity":
				var ed = getEntity(id);
				_checkUse( project.isEntityDefUsed(ed) );
				project.defs.removeEntityDef(ed);
				editor.ge.emit( EntityDefRemoved );

			case "field":
				var fd = getField(args.parent, id);
				var isUsed = false;
				project.iterateAllFieldInstances( fi->if( fi.defUid==fd.uid )
					for(i in 0...fi.getArrayLength())
						if( !fi.isUsingDefault(i) )
							isUsed = true
				);
				_checkUse(isUsed);
				getFields(args.parent).remove(fd);
				project.tidy();
				editor.ge.emit( FieldDefRemoved(fd) );

			case "layer":
				var ld = getLayer(id);
				if( project.defs.layers.length==1 )
					throw "The last layer can't be deleted";
				var isUsed = project.defs.isLayerSourceOfAnotherOne(ld);
				for(w in project.worlds)
				for(l in w.levels)
					if( ld.type!=AutoLayer && !l.getLayerInstance(ld).isEmpty() )
						isUsed = true;
				_checkUse(isUsed);
				var uid = ld.uid;
				project.defs.removeLayerDef(ld);
				editor.ge.emit( LayerDefRemoved(uid) );

			case "tileset":
				var td = getTileset(id);
				var isUsed = false;
				for(ld in project.defs.layers)
					if( ld.tilesetDefUid==td.uid )
						isUsed = true;
				for(ed in project.defs.entities)
					if( ed.tilesetId==td.uid || ed.tileRect!=null && ed.tileRect.tilesetUid==td.uid )
						isUsed = true;
				_checkUse(isUsed);
				project.defs.removeTilesetDef(td);
				editor.ge.emit( TilesetDefRemoved(td) );

			case "enum":
				var ed = getEnum(id);
				_checkUse( project.isEnumDefUsed(ed) );
				project.defs.removeEnumDef(ed);
				editor.ge.emit( EnumDefRemoved );

			case "enum_value":
				var ed = getEnum(args.parent);
				if( ed.isExternal() || !ed.hasValue(id) )
					throw 'Unknown value "$id", or the enum is external';
				_checkUse( project.isEnumValueUsed(ed, id) );
				ed.removeValue(id);
				project.tidy();
				editor.ge.emit( EnumDefValueRemoved );

			case "intgrid_value":
				var ld = getLayer(args.parent);
				var iv = Lambda.find( ld.getAllIntGridValues(), iv->(iv.value:Dynamic)==id || (iv.identifier:Dynamic)==id );
				if( iv==null )
					throw 'Unknown value "$id" in ${ld.identifier}';
				if( ld.countIntGridValues()==1 )
					throw "The last value can't be deleted";
				var isUsed = project.isIntGridValueUsed(ld, iv.value);
				_checkUse(isUsed);
				ld.removeIntGridValue(iv.value);
				project.tidy();
				editor.ge.emit( LayerDefIntGridValueRemoved(ld.uid, iv.value, isUsed) );

			case "rule_group":
				var ld = getLayer(args.parent);
				var rg = getGroup(ld, id);
				_checkUse(rg.rules.length>0);
				ld.removeRuleGroup(rg);
				project.tidy();
				refreshRules(ld);

			case _: throw "Unknown kind: "+args.kind;
		}
		editor.needSaving = true;
		editor.updateTitle();
		return { deleted:id };
	}
}

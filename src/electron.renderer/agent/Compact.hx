package agent;

import data.inst.EntityInstance;

/**
	Short forms of what is sent to agents: every character of a result is paid again on each following turn.
**/
class Compact {
	static inline var SHORT_IID = 8;

	static function eachEntity(p:data.Project, cb:EntityInstance->Void) {
		for(w in p.worlds)
		for(l in w.levels)
		for(li in l.layerInstances)
		for(ei in li.entityInstances)
			cb(ei);
	}


	/** Returns a function giving the first characters of an iid, or all of it if they are ambiguous or unknown. **/
	public static function iidShortener(p:data.Project) : Null<String>->Null<String> {
		var counts = new Map<String,Int>();
		eachEntity(p, ei->{
			var s = ei.iid.substr(0, SHORT_IID);
			counts.set( s, counts.exists(s) ? counts.get(s)+1 : 1 );
		});
		return iid->{
			if( iid==null )
				return null;
			var s = iid.substr(0, SHORT_IID);
			return counts.get(s)==1 && p.getEntityInstanceByIid(iid)!=null ? s : iid;
		}
	}


	/** Find an entity from its iid or its first characters. Null if it doesn't exist. **/
	public static function findEntity(p:data.Project, id:Dynamic) : Null<EntityInstance> {
		if( id==null )
			return null;
		var iid = Std.string(id);
		var exact = p.getEntityInstanceByIid(iid);
		if( exact!=null || iid.length<SHORT_IID )
			return exact;

		var found : EntityInstance = null;
		eachEntity(p, ei->{
			if( StringTools.startsWith(ei.iid, iid) ) {
				if( found!=null )
					throw 'Several entities have an iid starting with "$iid": use more characters';
				found = ei;
			}
		});
		return found;
	}


	/** Field values in the format accepted by `edit`, with full iids **/
	public static function readFields(ei:EntityInstance) : Dynamic {
		var fields : Dynamic = {};
		for(fd in ei.def.fieldDefs) {
			var v : Dynamic = ei.getFieldInstance(fd,true).getFullJsonValue();
			var convert : Dynamic->Dynamic = switch fd.type {
				case F_EntityRef: v->v.entityIid;
				case F_Tile: v->[v.x, v.y, v.w, v.h];
				case F_Point: v->[v.cx, v.cy];
				case _: null;
			}
			if( convert!=null && v!=null )
				v = fd.isArray ? (v:Array<Dynamic>).map( v->v==null ? null : convert(v) ) : convert(v);
			Reflect.setField(fields, fd.identifier, v);
		}
		return fields;
	}


	/**
		{Identifier: [[iid, x, y, {fields}?, [width,height]?], ...]}, and {fields, at:[[iid,x,y], ...]} for those having the same fields.
		There are no iids if `short` is null, except in refs.
	**/
	public static function entities(all:Array<EntityInstance>, short:Null< Null<String>->Null<String> >) : Dynamic {
		var out : Dynamic = {};
		var groups : Map<String, { fields:Dynamic, rows:Array<Array<Dynamic>>, into:Array<Dynamic> }> = new Map();
		var order = [];
		for(ei in all) {
			var row : Array<Dynamic> = short==null ? [ ei.x, ei.y ] : [ short(ei.iid), ei.x, ei.y ];
			var fields = readFields(ei);
			for(fd in ei.def.fieldDefs) {
				var v : Dynamic = Reflect.field(fields, fd.identifier);
				if( isEmpty(v) )
					Reflect.deleteField(fields, fd.identifier);
				else if( fd.type==F_EntityRef && short!=null )
					Reflect.setField( fields, fd.identifier, fd.isArray ? (v:Array<Dynamic>).map( iid->short(iid) ) : short(v) );
			}
			if( ei.customWidth!=null || ei.customHeight!=null )
				row.push([ei.width, ei.height]);

			var id = ei.def.identifier;
			if( !Reflect.hasField(out,id) )
				Reflect.setField(out, id, []);
			var into : Array<Dynamic> = Reflect.field(out,id);
			if( Reflect.fields(fields).length==0 ) {
				into.push(row);
				continue;
			}
			var key = id + haxe.Json.stringify(fields);
			if( !groups.exists(key) ) {
				groups.set( key, { fields:fields, rows:[], into:into } );
				order.push(key);
			}
			groups.get(key).rows.push(row);
		}

		for(key in order) {
			var g = groups.get(key);
			if( g.rows.length==1 ) {
				g.rows[0].insert(short==null ? 2 : 3, g.fields);
				g.into.push(g.rows[0]);
			}
			else
				g.into.push({ fields:g.fields, at:g.rows });
		}
		return out;
	}


	static function isEmpty(v:Dynamic) {
		return v==null || Std.isOfType(v,Array) && (v:Array<Dynamic>).length==0;
	}


	/** Remove empty, false and read-only properties. Their names are kept in `unset` at the root. **/
	public static function def(json:Dynamic, isRoot=true) : Dynamic {
		var out : Dynamic = {};
		var unset = [];
		for(k in Reflect.fields(json)) {
			if( k.substr(0,2)=="__" )
				continue;
			var v : Dynamic = Reflect.field(json, k);
			if( isEmpty(v) || Std.isOfType(v,String) && (v:String).length==0 || Std.isOfType(v,Bool) && !(v:Bool) )
				unset.push(k);
			else if( Std.isOfType(v,Array) )
				Reflect.setField( out, k, (v:Array<Dynamic>).map( e->isObject(e) ? def(e,false) : e ) );
			else
				Reflect.setField( out, k, isObject(v) ? def(v,false) : v );
		}
		if( isRoot && unset.length>0 )
			out.unset = unset.join(",");
		return out;
	}

	static inline function isObject(v:Dynamic) return Type.typeof(v)==TObject;


	static final LEGEND_CHARS = "#abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

	/**
		Rows of characters, without the empty cells around the content. `get` returns null for empty cells, or a key which `describe` turns into the legend value.
		Returns null if there are too many different values.
	**/
	public static function rows(left:Int, top:Int, right:Int, bottom:Int, get:(cx:Int,cy:Int)->Null<String>, describe:String->Dynamic, ?isUnknown:(cx:Int,cy:Int)->Bool) : Dynamic {
		var minX = right, minY = bottom, maxX = left-1, maxY = top-1;
		for(cy in top...bottom)
		for(cx in left...right)
			if( get(cx,cy)!=null ) {
				minX = M.imin(minX,cx);
				minY = M.imin(minY,cy);
				maxX = M.imax(maxX,cx);
				maxY = M.imax(maxY,cy);
			}

		var chars : Map<String,String> = new Map();
		var legend : Dynamic = {};
		var count = 0;
		var rows = [];
		for(cy in minY...maxY+1) {
			var row = new StringBuf();
			for(cx in minX...maxX+1) {
				var v = get(cx,cy);
				if( v==null ) {
					row.add( isUnknown!=null && isUnknown(cx,cy) ? " " : "." );
					continue;
				}
				if( !chars.exists(v) ) {
					if( count>=LEGEND_CHARS.length )
						return null;
					var c = LEGEND_CHARS.charAt(count++);
					chars.set(v, c);
					Reflect.setField(legend, c, describe(v));
				}
				row.add( chars.get(v) );
			}
			rows.push(row.toString());
		}
		return rows.length==0 ? { rows:rows } : { at:[minX,minY], legend:legend, rows:rows };
	}
}

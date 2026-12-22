package agent;

import js.node.Buffer;

/**
	Pictures of anything that isn't a level, to choose what to place before placing it.
**/
@:access(agent.LevelPicture)
class Pictures {
	static inline var MAX_SIZE = 1400;
	static inline var BG = 0x59606c;

	static inline function getProject() return Editor.ME.project;


	/** Region is in tileset cells **/
	public static function tileset(td:data.def.TilesetDef, region:{ cx:Int, cy:Int, wid:Int, hei:Int }) : Buffer {
		var g = td.tileGridSize;
		var margin = LevelPicture.MARGIN;
		var maxScale = (MAX_SIZE-margin) / ( M.imax(region.wid, region.hei)*g );
		var scale = maxScale>=1 ? M.fmin(6, M.floor(maxScale)) : maxScale;

		var root = new h2d.Object();
		var content = new h2d.Object(root);
		content.setPosition(margin, margin);
		content.setScale(scale);
		var tg = new h2d.TileGroup(td.getAtlasTile(), content);
		var atlas = td.getAtlasTile();
		for(cy in 0...region.hei)
		for(cx in 0...region.wid) {
			var tid = td.getTileId(region.cx+cx, region.cy+cy);
			tg.add( cx*g, cy*g, atlas.sub(td.getTileSourceX(tid), td.getTileSourceY(tid), g, g) );
		}
		LevelPicture.renderGrid(root, region, g*scale);
		return LevelPicture.capture( root, M.ceil(region.wid*g*scale)+margin, M.ceil(region.hei*g*scale)+margin, BG );
	}


	/** Contact sheet, with the name of each entity under its sprite **/
	public static function entities(eds:Array<data.def.EntityDef>) : Buffer {
		var columns = M.imin(7, eds.length);
		var wid = 196;
		var hei = 150;
		var labelHei = 34;

		var root = new h2d.Object();
		for(i in 0...eds.length) {
			var ed = eds[i];
			var box = new h2d.Object(root);
			box.setPosition( (i%columns)*wid, Std.int(i/columns)*hei );

			var frame = new h2d.Graphics(box);
			frame.beginFill(0x1e2229);
			frame.drawRect(0, hei-labelHei, wid, labelHei);
			frame.endFill();
			frame.lineStyle(1, 0x1e2229);
			frame.drawRect(0, 0, wid, hei);

			var maxScale = M.fmin( (wid-12)/ed.width, (hei-labelHei-12)/ed.height );
			var s = maxScale>=1 ? M.fmin(4, M.floor(maxScale)) : maxScale;
			var core = display.EntityRender.renderCore(ed).wrapper;
			box.addChild(core);
			core.setScale(s);
			core.setPosition(
				M.round( wid*0.5 + (ed.pivotX-0.5)*ed.width*s ),
				M.round( (hei-labelHei)*0.5 + (ed.pivotY-0.5)*ed.height*s )
			);

			var tf = new h2d.Text(Assets.fontPixel, box);
			tf.maxWidth = wid-8;
			tf.text = splitLabel(ed.identifier) + '  ${ed.width}x${ed.height}';
			tf.setPosition(4, hei-labelHei+3);
		}
		return LevelPicture.capture( root, columns*wid, M.ceil(eds.length/columns)*hei, BG );
	}

	/** Long identifiers have no space to wrap at **/
	static function splitLabel(id:String) {
		if( id.length<=26 )
			return id;
		var cut = id.lastIndexOf("_", 26);
		return cut<=0 ? id : id.substr(0,cut+1) + "\n" + id.substr(cut+1);
	}


	/** Region is in world pixels **/
	public static function world(levels:Array<data.Level>, left:Int, top:Int, wid:Int, hei:Int) : Buffer {
		var scale = M.fmin( 2, MAX_SIZE / M.imax(wid,hei) );
		var root = new h2d.Object();
		var renders = [];
		var labels = new h2d.Object();
		for(l in levels) {
			var content = new h2d.Object(root);
			content.setPosition( (l.worldX-left)*scale, (l.worldY-top)*scale );
			content.setScale(scale);
			LevelPicture.renderContent(l, content, null, renders);

			var outline = new h2d.Graphics(labels);
			outline.lineStyle(1, 0xffcc00);
			outline.drawRect( (l.worldX-left)*scale, (l.worldY-top)*scale, l.pxWid*scale, l.pxHei*scale );
			var tf = new h2d.Text(Assets.fontPixel, labels);
			tf.text = l.identifier;
			tf.dropShadow = { dx:1, dy:1, color:0x0, alpha:1 };
			tf.setPosition( M.round((l.worldX-left)*scale)+3, M.round((l.worldY-top)*scale)+2 );
		}
		root.addChild(labels);
		var png = LevelPicture.capture( root, M.imax(1,M.ceil(wid*scale)), M.imax(1,M.ceil(hei*scale)), 0x1e2229, renders );
		for(lr in renders)
			lr.dispose();
		return png;
	}
}

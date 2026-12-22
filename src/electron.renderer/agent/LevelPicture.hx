package agent;

import js.node.Buffer;

/**
	Offscreen render of any level, even if it isn't the visible one.
**/
class LevelPicture {
	/** Longest side in px. A picture costs about width*height/750 tokens. **/
	public static inline var DEFAULT_SIZE = 1000;
	static inline var MAX_SCALE = 4;
	static inline var MARGIN = 20;

	/** Returns PNG data. Region is in cells of the project default grid. **/
	public static function render(l:data.Level, region:{ cx:Int, cy:Int, wid:Int, hei:Int }, ?onlyLayerUids:Array<Int>, showGrid:Bool, maxSize=DEFAULT_SIZE) : Buffer {
		var g = Editor.ME.project.defaultGridSize;
		var pxWid = region.wid*g;
		var pxHei = region.hei*g;
		var margin = showGrid ? MARGIN : 0;

		var maxScale = (maxSize-margin) / M.imax(pxWid, pxHei);
		var scale = maxScale>=1 ? M.fmin(MAX_SCALE, M.floor(maxScale)) : maxScale;
		var texWid = M.ceil(pxWid*scale) + margin;
		var texHei = M.ceil(pxHei*scale) + margin;

		var root = new h2d.Object();
		var content = new h2d.Object(root);
		content.setScale(scale);
		content.setPosition( margin - region.cx*g*scale, margin - region.cy*g*scale );

		var layerRenders = [];
		renderContent(l, content, onlyLayerUids, layerRenders);

		if( showGrid )
			renderGrid(root, region, g*scale);

		var png = capture(root, texWid, texHei, 0x1e2229, layerRenders);
		for(lr in layerRenders)
			lr.dispose();
		return png;
	}


	/** Caller has to dispose `layerRenders` after the capture **/
	static function renderContent(l:data.Level, content:h2d.Object, onlyLayerUids:Null<Array<Int>>, layerRenders:Array<display.LayerRender>) {
		// Background
		var bg = new h2d.Bitmap( h2d.Tile.fromColor(l.getBgColor()), content );
		bg.scaleX = l.pxWid;
		bg.scaleY = l.pxHei;
		l.createBgTiledTexture(content);

		// Layers
		l.iterateLayerInstancesBottomToTop( li->{
			if( onlyLayerUids==null ? !li.visible : !onlyLayerUids.contains(li.layerDefUid) )
				return;

			var wrapper = new h2d.Object(content);
			wrapper.alpha = li.def.displayOpacity;
			if( li.def.type==Entities )
				for( ei in li.getEntityInstancesInDisplayOrder() ) {
					var core = display.EntityRender.renderCore(ei, li.def).wrapper;
					core.setPosition(ei.x, ei.y);
					wrapper.addChild(core);
				}
			else {
				var lr = new display.LayerRender();
				lr.render(li, wrapper);
				layerRenders.push(lr);
			}
		});
	}


	static function capture(root:h2d.Object, wid:Int, hei:Int, bg:Int, ?layerRenders:Array<display.LayerRender>) : Buffer {
		// h2d.Mask clips before updating its own position, so it would be wrong in the first and only frame
		if( layerRenders!=null )
			for(lr in layerRenders) {
				var mask = @:privateAccess lr.mask;
				if( mask!=null )
					mask.getAbsPos();
			}

		var tex = new h3d.mat.Texture(wid, hei, [Target]);
		tex.clear(bg);
		root.drawTo(tex);
		var pixels = tex.capturePixels();
		var png = encodePng(pixels);
		pixels.dispose();
		tex.dispose();
		return png;
	}


	static function renderGrid(root:h2d.Object, region:{ cx:Int, cy:Int, wid:Int, hei:Int }, cellSize:Float) {
		var wid = region.wid*cellSize;
		var hei = region.hei*cellSize;

		// Hide what's rendered in the margin
		var margin = new h2d.Graphics(root);
		margin.beginFill(0x1e2229);
		margin.drawRect(0, 0, MARGIN+wid, MARGIN);
		margin.drawRect(0, 0, MARGIN, MARGIN+hei);
		margin.endFill();

		var lines = new h2d.Graphics(root);
		lines.setPosition(MARGIN, MARGIN);

		// Avoid overlapping labels
		var step = 5;
		while( step*cellSize<28 )
			step *= 2;

		function _label(v:Int, x:Float, y:Float) {
			var tf = new h2d.Text(Assets.fontPixel, root);
			tf.text = Std.string(v);
			tf.setPosition( M.round(x), M.round(y) );
		}

		for( i in 0...region.wid+1 ) {
			var isMain = (region.cx+i) % step == 0;
			if( !isMain && cellSize<8 )
				continue;
			lines.lineStyle(1, 0xffffff, isMain ? 0.45 : 0.12);
			lines.moveTo(i*cellSize, 0);
			lines.lineTo(i*cellSize, hei);
			if( isMain && i<region.wid )
				_label(region.cx+i, MARGIN+i*cellSize+2, 4);
		}
		for( i in 0...region.hei+1 ) {
			var isMain = (region.cy+i) % step == 0;
			if( !isMain && cellSize<8 )
				continue;
			lines.lineStyle(1, 0xffffff, isMain ? 0.45 : 0.12);
			lines.moveTo(0, i*cellSize);
			lines.lineTo(wid, i*cellSize);
			if( isMain && i<region.hei )
				_label(region.cy+i, 1, MARGIN+i*cellSize+2);
		}
	}


	/** Pixels.toPNG() compresses in pure JS, which is too slow here **/
	static function encodePng(pixels:hxd.Pixels) : Buffer {
		pixels.convert(RGBA);
		var src = Buffer.hxFromBytes(pixels.bytes);
		var rowLen = pixels.width*4;
		var raw = Buffer.alloc( (rowLen+1) * pixels.height );
		for( y in 0...pixels.height )
			src.copy( raw, y*(rowLen+1)+1, pixels.offset+y*rowLen, pixels.offset+(y+1)*rowLen );
		// Alpha is meaningless in the captured texture
		for( y in 0...pixels.height )
			for( x in 0...pixels.width )
				raw[ y*(rowLen+1) + 1 + x*4 + 3 ] = 255;

		var header = Buffer.alloc(13);
		header.writeUInt32BE(pixels.width, 0);
		header.writeUInt32BE(pixels.height, 4);
		header[8] = 8; // bits per channel
		header[9] = 6; // RGBA

		function _chunk(type:String, data:Buffer) {
			var typeAndData = Buffer.concat([ Buffer.from(type,"ascii"), data ]);
			var out = Buffer.alloc(8);
			out.writeUInt32BE(data.length, 0);
			typeAndData.copy(out, 4, 0, 4);
			var crc = Buffer.alloc(4);
			crc.writeInt32BE( haxe.crypto.Crc32.make(typeAndData.hxToBytes()), 0 );
			return Buffer.concat([ out.slice(0,4), typeAndData, crc ]);
		}

		return Buffer.concat([
			Buffer.from([0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]),
			_chunk("IHDR", header),
			_chunk("IDAT", js.node.Zlib.deflateSync(raw, { level:3 })),
			_chunk("IEND", Buffer.alloc(0)),
		]);
	}
}

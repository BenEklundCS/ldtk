package misc;

private typedef DiskLevel = {
	var json : ldtk.Json.LevelJson;
	var hash : String;
	/** <LayerDefUid, hash of auto-layer tiles> **/
	var autoTiles : Map<Int,String>;
}

private typedef DiskState = {
	var json : ldtk.Json.ProjectJson;
	/** Hash of everything except level contents **/
	var projectHash : String;
	/** <LayerDefUid, hash of everything that has an effect on auto-layer tiles> **/
	var rules : Map<Int, String>;
	/** <Level IID, DiskLevel> **/
	var levels : Map<String, DiskLevel>;
}

/**
	Hot-reloads the project when its file is modified outside of LDtk.

	Changes are merged level by level: only levels that changed on disk are replaced, and unsaved
	changes in other levels are kept. User is only asked when the same part was changed on both sides.

	Scripts usually can't run auto-layer rules, so tiles are updated here if they only changed cells or rules.
**/
class ProjectSync extends dn.Process {
	static inline var DEBOUNCE_MS = 60;
	static inline var RETRY_MS = 150;
	static inline var MAX_PARSE_RETRIES = 20;

	var editor(get,never) : Editor; inline function get_editor() return Editor.ME;
	var project(get,never) : data.Project; inline function get_project() return Editor.ME.project;

	var watchers : Array<js.node.fs.FSWatcher> = [];
	var watchedPath : Null<String>;
	var timer : Null<js.node.Timers.Timeout>;
	var parseRetries = 0;
	var waitingForUser = false;

	/** File content as of last load, save or reload, without the JSON objects **/
	var knownProjectHash : Null<String>;
	var knownLevelHashes : Map<String,String> = new Map();
	var knownAutoTiles : Map<String, Map<Int,String>> = new Map();
	var knownRules : Map<Int, String> = new Map();
	/** Levels (IIDs) whose auto-layer tiles are outdated in the file, but not in the editor **/
	var outdatedOnDisk : Map<String,Bool> = new Map();
	var knownFingerprint : Null<String>;


	public function new() {
		super(Editor.ME);
		editor.ge.addGlobalListener(onGlobalEvent);
	}

	override function onDispose() {
		super.onDispose();
		editor.ge.removeListener(onGlobalEvent);
		stopWatching();
	}

	function onGlobalEvent(e:GlobalEvent) {
		switch e {
			case ProjectSelected if( watchedPath!=project.filePath.full ):
				start();

			case ProjectSaved:
				if( watchedPath!=project.filePath.full )
					start();
				else
					markAsKnown();

			case _:
		}
	}


	function start() {
		stopWatching();
		watchedPath = project.filePath.full;
		if( project.isBackup() )
			return;

		// Watching the directory, because many programs save by replacing the file, which would break a file watcher
		watchDir( project.getProjectDir(), project.filePath.fileWithExt );
		if( project.externalLevels )
			watchDir( project.getAbsExternalFilesDir() );
		markAsKnown();
	}

	function watchDir(dir:String, ?onlyFile:String) {
		if( !NT.fileExists(dir) )
			return;
		try {
			var w = js.node.Fs.watch(dir, (_,name:String)->{
				if( onlyFile==null ? StringTools.endsWith(name, "."+Const.LEVEL_EXTENSION) : name==onlyFile )
					planCheck(DEBOUNCE_MS);
			});
			w.on("error", (_)->App.LOG.error("ProjectSync watcher failed for: "+dir));
			watchers.push(w);
		}
		catch(e:Dynamic) {
			App.LOG.error('Could not watch $dir: $e');
		}
	}

	function stopWatching() {
		if( timer!=null )
			js.Node.clearTimeout(timer);
		timer = null;
		for(w in watchers)
			w.close();
		watchers = [];
		watchedPath = null;
	}


	/** Uses a Node timer because editor updates are paused when the window is hidden **/
	function planCheck(ms:Int) {
		if( timer!=null )
			js.Node.clearTimeout(timer);
		timer = js.Node.setTimeout( ()->{
			timer = null;
			if( !destroyed )
				check();
		}, ms);
	}


	function check() {
		if( waitingForUser || getFingerprint()==knownFingerprint )
			return;

		if( !editor.canApplyExternalChanges() || App.ME.hasInputFocus() ) {
			planCheck(RETRY_MS);
			return;
		}

		var t = haxe.Timer.stamp();
		var fingerprint = getFingerprint();
		var disk = readDisk();
		if( disk==null ) {
			// The other program is probably still writing it
			if( parseRetries++<MAX_PARSE_RETRIES )
				planCheck(RETRY_MS);
			else {
				parseRetries = 0;
				N.error("The project file was modified by another program, but it can't be read.");
			}
			return;
		}
		parseRetries = 0;

		var projectChanged = disk.projectHash!=knownProjectHash;
		var changedIids = [];
		for( e in disk.levels.keyValueIterator() )
			if( knownLevelHashes.get(e.key)!=e.value.hash )
				changedIids.push(e.key);

		if( !projectChanged && changedIids.length==0 ) {
			remember(disk, fingerprint);
			return;
		}

		// Look for things modified on both sides
		var conflicts : Array<String> = [];
		if( projectChanged && editor.unsavedProject )
			conflicts.push("Project settings or definitions");
		for( l in getUnsavedLevels() )
			if( changedIids.contains(l.iid) || !disk.levels.exists(l.iid) && !editor.unsavedProject )
				conflicts.push(l.identifier);

		if( conflicts.length>0 ) {
			askUser(disk, fingerprint, conflicts);
			return;
		}

		if( projectChanged )
			reloadProject(disk, true);
		else
			reloadLevels(disk, changedIids);
		remember(disk, fingerprint);

		var ms = M.round( (haxe.Timer.stamp()-t)*1000 );
		App.LOG.fileOp('Hot-reloaded in ${ms}ms (project=$projectChanged levels=${changedIids.length})');
		N.quick( projectChanged ? "Project reloaded" : changedIids.length==1 ? project.getLevelAnywhere(changedIids[0]).identifier+" reloaded" : changedIids.length+" levels reloaded" );
	}


	function askUser(disk:DiskState, fingerprint:String, conflicts:Array<String>) {
		waitingForUser = true;
		function _done() {
			waitingForUser = false;
			planCheck(DEBOUNCE_MS); // could have changed again in the meantime
		}
		new ui.modal.dialog.Choice(
			L.t._("The project file was modified by another program, but you also have unsaved changes in:\n::list::", { list:conflicts.join(", ") }),
			[
				{
					label: "Load the file (my unsaved changes are lost)",
					cb: ()->{
						reloadProject(disk, false);
						remember(disk, fingerprint);
						_done();
					},
				},
				{
					label: "Keep my version (the file is overwritten on next save)",
					className: "gray",
					cb: ()->{
						remember(disk, fingerprint);
						editor.needSaving = true;
						editor.updateTitle();
						_done();
					},
				},
			],
			L.t._("File modified"),
			false
		);
	}


	function getUnsavedLevels() : Array<data.Level> {
		return [
			for(w in project.worlds)
			for(l in w.levels)
				if( editor.unsavedLevels.exists(l.uid) )
					l
		];
	}


	/** Replace given levels, each one being an undoable step **/
	function reloadLevels(disk:DiskState, iids:Array<String>) {
		var needSaving = editor.needSaving;
		var olds : Array<data.Level> = [];
		var reloaded : Array<data.Level> = [];
		for(iid in iids) {
			var old = project.getLevelAnywhere(iid);
			editor.getOrCreateLevelTimeline(old); // stores previous state
			var w = old._world;
			var l = data.Level.fromJson(project, w, disk.levels.get(iid).json, true);
			w.levels[ w.levels.indexOf(old) ] = l;
			olds.push(old);
			reloaded.push(l);
		}
		project.resetQuickLevelAccesses();
		for(l in reloaded)
			l.tidy(project, l._world);

		for(i in 0...iids.length)
			if( updateChangedCells(olds[i], reloaded[i], disk.levels.get(iids[i])) ) {
				outdatedOnDisk.set(iids[i], true);
				needSaving = true;
			}
			else
				outdatedOnDisk.remove(iids[i]);

		for(l in reloaded) {
			editor.ge.emit( LevelRestoredFromHistory(l) );
			editor.ge.emit( LevelSettingsChanged(l) );
			editor.getOrCreateLevelTimeline(l).saveFullLevelState();
			editor.unsavedLevels.remove(l.uid);
		}

		editor.needSaving = needSaving;
		editor.updateTitle();
	}


	/**
		Update auto-layers around cells that differ between two versions of a level, unless their tiles were also updated on disk.
		Return TRUE if anything was updated.
	**/
	function updateChangedCells(old:data.Level, l:data.Level, disk:DiskLevel) : Bool {
		var updated = false;
		for( li in l.layerInstances ) {
			if( !li.def.isAutoLayer() || !hasSameTilesOnDisk(l.iid, li.layerDefUid, disk) )
				continue;

			var bounds : Null<{ left:Int, right:Int, top:Int, bottom:Int }> = null;
			var resized = false;
			for( source in l.layerInstances ) {
				if( !isSourceOf(source, li) )
					continue;
				var oldSource = old.getLayerInstance(source.layerDefUid);
				if( oldSource.cWid!=source.cWid || oldSource.cHei!=source.cHei ) {
					resized = true;
					break;
				}
				for( cy in 0...source.cHei )
				for( cx in 0...source.cWid )
					if( source.getIntGrid(cx,cy)!=oldSource.getIntGrid(cx,cy) || source.hasAnyGridTile(cx,cy)!=oldSource.hasAnyGridTile(cx,cy) )
						if( bounds==null )
							bounds = { left:cx, right:cx, top:cy, bottom:cy };
						else {
							bounds.left = M.imin(bounds.left, cx);
							bounds.right = M.imax(bounds.right, cx);
							bounds.bottom = cy;
						}
			}

			if( resized )
				li.applyAllRules();
			else {
				// Tiles in the file could be outdated since a previous reload, but not ours
				li.autoTilesCache = old.getLayerInstance(li.layerDefUid).autoTilesCache;
				if( bounds!=null )
					li.applyAllRulesAt( bounds.left, bounds.top, bounds.right-bounds.left+1, bounds.bottom-bounds.top+1 );
			}
			if( resized || bounds!=null || outdatedOnDisk.exists(l.iid) )
				updated = true;
		}
		if( updated )
			l.invalidateJsonCache();
		return updated;
	}

	/** TRUE if rules of `li` depend on the content of `source` **/
	function isSourceOf(source:data.inst.LayerInstance, li:data.inst.LayerInstance) {
		return source==li && li.def.type==IntGrid
			|| li.def.autoSourceLayerDefUid==source.layerDefUid
			|| li.def.layerUidsPreventingAutoTilingHere.contains(source.layerDefUid);
	}

	function hasSameTilesOnDisk(levelIid:String, layerDefUid:Int, disk:DiskLevel) {
		var known = knownAutoTiles.get(levelIid);
		return known!=null && known.exists(layerDefUid) && known.get(layerDefUid)==disk.autoTiles.get(layerDefUid);
	}


	/** Update auto-layers of a project that was just loaded, and return IIDs of updated levels **/
	function updateRules(p:data.Project, disk:DiskState, ignoredLevels:Map<String,Dynamic>) : Array<String> {
		var updated = [];
		for( w in p.worlds )
		for( l in w.levels ) {
			// Cells changed too, or tiles were already outdated: run everything
			var diskLevel = disk.levels.get(l.iid);
			var isKept = ignoredLevels.exists(l.iid);
			var levelChanged = !isKept && diskLevel!=null && ( outdatedOnDisk.exists(l.iid) || knownLevelHashes.get(l.iid)!=diskLevel.hash );

			// Same content as the level being replaced, which has up-to-date tiles
			var current = project.getLevelAnywhere(l.iid);
			var canReuseTiles = levelChanged && current!=null && !editor.unsavedLevels.exists(current.uid) && knownLevelHashes.get(l.iid)==diskLevel.hash;

			var any = false;
			for( li in l.layerInstances ) {
				if( !li.def.isAutoLayer() || !isKept && ( diskLevel==null || !hasSameTilesOnDisk(l.iid, li.layerDefUid, diskLevel) ) )
					continue;
				var rulesChanged = knownRules.get(li.layerDefUid)!=disk.rules.get(li.layerDefUid);
				if( canReuseTiles && !rulesChanged ) {
					li.autoTilesCache = current.getLayerInstance(li.layerDefUid).autoTilesCache;
					any = true;
				}
				else if( levelChanged || rulesChanged ) {
					li.applyAllRules(); // applyRuleToFullLayer() is faster, but it misses some matches between areas
					any = true;
				}
			}
			if( any ) {
				l.invalidateJsonCache();
				updated.push(l.iid);
			}
		}
		return updated;
	}


	function reloadProject(disk:DiskState, keepUnsavedLevels:Bool) {
		var kept = new Map();
		if( keepUnsavedLevels )
			for( l in getUnsavedLevels() )
				kept.set(l.iid, l.toJson(true));

		forEachLevelArray(disk.json, (levels)->{
			for(i in 0...levels.length)
				levels[i] = kept.exists(levels[i].iid) ? kept.get(levels[i].iid) : disk.levels.get(levels[i].iid).json;
		});

		var p = data.Project.fromJson(project.filePath.full, disk.json);
		p.tidy();
		p.takeImagesFrom(project);
		var updated = updateRules(p, disk, kept);
		outdatedOnDisk = [ for(iid in updated) iid => true ];
		editor.replaceProject(p);

		for( iid in kept.keys() )
			editor.unsavedLevels.set( project.getLevelAnywhere(iid).uid, true );
		editor.needSaving = getUnsavedLevels().length>0 || updated.length>0;
		editor.updateTitle();
	}



	/*** DISK STATE ******************************************/

	function markAsKnown() {
		var fingerprint = getFingerprint();
		var disk = readDisk();
		if( disk!=null )
			remember(disk, fingerprint);
		outdatedOnDisk = new Map();
	}

	function remember(disk:DiskState, fingerprint:String) {
		knownFingerprint = fingerprint;
		knownProjectHash = disk.projectHash;
		knownRules = disk.rules;
		knownLevelHashes = [ for(e in disk.levels.keyValueIterator()) e.key => e.value.hash ];
		knownAutoTiles = [ for(e in disk.levels.keyValueIterator()) e.key => e.value.autoTiles ];
	}


	/** Identifies a version of the files, without reading them **/
	function getFingerprint() : String {
		var paths = [ project.filePath.full ];
		if( project.externalLevels ) {
			var dir = project.getAbsExternalFilesDir();
			if( NT.fileExists(dir) )
				for( f in NT.readDir(dir) )
					if( StringTools.endsWith(f, "."+Const.LEVEL_EXTENSION) )
						paths.push(dir+"/"+f);
		}
		return paths.map( p->{
			try {
				var s = js.node.Fs.statSync(p);
				p+":"+s.mtime.getTime()+":"+s.size;
			}
			catch(_) p+":missing";
		}).join("|");
	}


	function forEachLevelArray(json:ldtk.Json.ProjectJson, cb:Array<ldtk.Json.LevelJson>->Void) {
		if( json.levels!=null )
			cb(json.levels);
		if( json.worlds!=null )
			for(w in json.worlds)
				cb(w.levels);
	}


	/** Returns null if the files are not readable (yet) **/
	function readDisk() : Null<DiskState> {
		try {
			var json : ldtk.Json.ProjectJson = haxe.Json.parse( NT.readFileString(project.filePath.full) );
			if( json==null || json.defs==null )
				return null;

			var levels = new Map();
			var order = [];
			forEachLevelArray(json, (arr)->{
				order.push("world");
				for(l in arr) {
					var content = l;
					if( json.externalLevels && l.externalRelPath!=null )
						content = haxe.Json.parse( NT.readFileString( project.makeAbsoluteFilePath(l.externalRelPath) ) );
					order.push(l.iid+":"+l.uid);
					levels.set( l.iid, {
						json: content,
						hash: hash( haxe.Json.stringify(content) ),
						autoTiles: [
							for( li in content.layerInstances )
								li.layerDefUid => hash( haxe.Json.stringify(li.autoLayerTiles) )
						],
					});
				}
			});

			// Everything except levels, and except the table of contents (it's generated from levels)
			var head : Dynamic = {};
			for( k in Reflect.fields(json) )
				switch k {
					case "levels", "toc":
					case "worlds":
						head.worlds = json.worlds.map( w->{
							var copy = Reflect.copy(w);
							copy.levels = [];
							return copy;
						});
					case _:
						Reflect.setField(head, k, Reflect.field(json,k));
				}

			var valueGroups = json.defs.layers.map( ld->ld.intGridValues.map( iv->iv.value+":"+iv.groupUid ).join(",") ).join("|");
			return {
				json: json,
				projectHash: hash( haxe.Json.stringify(head) + order.join(",") ),
				rules: [ for(ld in json.defs.layers) ld.uid => hashRules(ld, valueGroups) ],
				levels: levels,
			}
		}
		catch(e:Dynamic) {
			App.LOG.warning("ProjectSync could not read the project: "+e);
			return null;
		}
	}

	static function hashRules(ld:ldtk.Json.LayerDefJson, valueGroups:String) : String {
		var groups = ld.autoRuleGroups.map( rg->{
			var copy = Reflect.copy(rg);
			copy.name = null;
			copy.collapsed = null;
			return copy;
		});
		return hash( haxe.Json.stringify([
			ld.tilesetDefUid, ld.autoSourceLayerDefUid, ld.gridSize,
			Reflect.field(ld,"autoTilesKilledByOtherLayerUid"), ld.layerUidsPreventingAutoTilingHere,
			valueGroups, groups,
		]) );
	}


	static inline function hash(str:String) : String {
		return js.node.Crypto.createHash("sha1").update(str).digest("hex");
	}
}

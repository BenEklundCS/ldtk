package misc;

class FileWatcher extends dn.Process {
	static var MAX_RETRIES = 3;

	var all : Array<{ watcher:js.node.fs.FSWatcher, path:String, cb:Void->Void }> = [];
	var queuedChanges : Map<String, { absPath:String, cb:Void->Bool, retry:Int }> = new Map();
	var reusables : Null< Map<String, { watcher:js.node.fs.FSWatcher, path:String, cb:Void->Void }> >;

	public function new() {
		super(Editor.ME);
		js.node.Require.require("fs");
	}

	public function watch(absFilePath:String, onChange:Void->Void) {
		if( reusables!=null && reusables.exists(absFilePath) ) {
			all.push( reusables.get(absFilePath) );
			reusables.remove(absFilePath);
			return;
		}

		if( !NT.fileExists(absFilePath) )
			return;

		stopWatchingAbs(absFilePath);

		try {
			App.LOG.fileOp("Watching file: "+absFilePath);
			var w = js.node.Fs.watch(absFilePath, (eventType:String,name)->{
				switch eventType {
					case null:

					case "rename":
						// TODO support renaming?

					case "change":
						App.LOG.fileOp("Changed on disk: "+absFilePath);
						if( isReadyToReload() ) {
							// Queue after 1s
							delayer.cancelById(absFilePath);
							delayer.addS(absFilePath, ()->{
								queueReloading(absFilePath, onChange);
							}, 1);
						}
						else {
							// Queue
							queueReloading(absFilePath, onChange);
						}

					case _:
				}
			});

			w.on("error", function(event,f) {
				App.LOG.error("FSWatcher failed for: "+absFilePath);
			});

			all.push({
				watcher: w,
				path: absFilePath,
				cb: onChange,
			});
		}
		catch(e:Dynamic) {
			App.LOG.error("Couldn't initialize FSWatcher for "+absFilePath);
		}
	}

	function queueReloading(absPath:String, onChange:Void->Void) {
		queuedChanges.set( absPath, {
			absPath: absPath,
			cb: ()->{
				try onChange() catch(_) return false;
				return true;
			},
			retry: 0,
		});
	}


	inline function isReadyToReload() {
		return App.ME.focused && !ui.modal.Progress.hasAny();
	}

	public function watchEnum(ed:data.def.EnumDef) {
		if( ed.externalRelPath!=null )
			watch(
				Editor.ME.project.makeAbsoluteFilePath(ed.externalRelPath),
				Editor.ME.reloadEnum.bind(ed)
			);
	}

	public function watchImage(relPath:String) {
		if( relPath!=null )
			watch(
				Editor.ME.project.makeAbsoluteFilePath(relPath),
				Editor.ME.onProjectImageChanged.bind(relPath)
			);
	}

	override function onDispose() {
		super.onDispose();
		clearAllWatches();
	}

	/** Files watched before and after running `cb` keep the same watcher, because creating hundreds of them is slow **/
	public function reuseWatchesDuring(cb:Void->Void) {
		reusables = [ for(w in all) w.path => w ];
		all = [];
		cb();
		for(w in reusables)
			w.watcher.close();
		reusables = null;
	}

	public function clearAllWatches() {
		App.LOG.fileOp("Cleared all file watches");
		queuedChanges = new Map();
		for( w in all )
			w.watcher.close();
		all = [];
	}

	public function stopWatchingRel(relFilePath:String) {
		stopWatchingAbs( Editor.ME.project.makeAbsoluteFilePath(relFilePath) );
	}

	public function stopWatchingAbs(absFilePath:String) {
		if( absFilePath==null )
			return;

		var i = 0;
		while( i<all.length )
			if( all[i].path==absFilePath ) {
				App.LOG.fileOp("Stopped watching: "+absFilePath);
				all[i].watcher.close();
				all.splice(i,1);
			}
			else
				i++;
	}

	override function postUpdate() {
		super.postUpdate();

		// Delayed changes
		if( isReadyToReload() && !cd.has("lock") ) {
			for(q in queuedChanges.keyValueIterator())
				if( q.value.cb() )
					queuedChanges.remove(q.key);
				else {
					q.value.retry++;
					if( q.value.retry>MAX_RETRIES ) {
						queuedChanges.remove(q.key);
						N.error("Failed "+MAX_RETRIES+" times, gave up.");
					}
					else {
						var fp = dn.FilePath.fromFile(q.value.absPath);
						N.error("Error reloading: "+fp.fileWithExt+"\nRetrying ("+q.value.retry+"/"+MAX_RETRIES+")...");
						cd.setS("lock",2);
					}
				}

		}
	}
}
package agent;

import js.node.Buffer;
import js.node.http.IncomingMessage;
import js.node.http.ServerResponse;

/**
	Local MCP server (Streamable HTTP transport, JSON responses only), which exposes the opened project to AI agents.
	See https://modelcontextprotocol.io/specification/2025-06-18/basic/transports
**/
class McpServer {
	static inline var HOST = "127.0.0.1";
	static inline var PATH = "/mcp";
	static inline var MAX_BODY_BYTES = 16*1024*1024;
	static var PROTOCOL_VERSIONS = ["2025-06-18", "2025-03-26", "2024-11-05"];

	var server : js.node.http.Server;
	var port : Int;
	var tools : AgentTools;

	public function new(port:Int) {
		this.port = port;
		tools = new AgentTools();
		server = js.node.Http.createServer(onRequest);
		server.on("error", (e:Dynamic)->{
			App.LOG.error('Agent server error: $e');
			N.error( e.code=="EADDRINUSE"
				? 'Agent server: port $port is already used, probably by another LDtk window.'
				: 'Agent server: ${e.message}'
			);
		});
		server.listen({ port:port, host:HOST }, ()->App.LOG.general("Agent server listening on "+getUrl(port)));
	}

	public static inline function getUrl(port:Int) {
		return 'http://$HOST:$port$PATH';
	}

	public function dispose() {
		server.close();
	}


	function onRequest(req:IncomingMessage, res:ServerResponse) {
		// Web pages must not be able to reach this server: browsers always send an Origin with cross-origin
		// POSTs, and checking Host blocks DNS rebinding.
		var host : String = cast req.headers.get("host");
		if( req.headers.exists("origin") || host!='$HOST:$port' && host!='localhost:$port' ) {
			send(res, 403);
			return;
		}
		if( req.url!=PATH ) {
			send(res, 404);
			return;
		}
		if( (cast req.method:String)!="POST" ) {
			send(res, 405);
			return;
		}

		var chunks : Array<Buffer> = [];
		var size = 0;
		req.on("data", (chunk:Buffer)->{
			size += chunk.length;
			if( size>MAX_BODY_BYTES ) {
				req.destroy();
				return;
			}
			chunks.push(chunk);
		});
		req.on("end", ()->{
			var msg : Dynamic = try haxe.Json.parse( Buffer.concat(chunks).toString("utf8") ) catch(_) null;
			if( msg==null )
				send(res, 400, makeError(null, -32700, "Parse error"));
			else if( Std.isOfType(msg, Array) )
				onBatch(msg, res);
			else
				onMessage(msg, (reply)->send(res, reply==null ? 202 : 200, reply));
		});
	}


	function onBatch(msgs:Array<Dynamic>, res:ServerResponse) {
		var replies = [];
		function _next(i:Int) {
			if( i>=msgs.length )
				send(res, replies.length==0 ? 202 : 200, replies.length==0 ? null : replies);
			else
				onMessage(msgs[i], (reply)->{
					if( reply!=null )
						replies.push(reply);
					_next(i+1);
				});
		}
		_next(0);
	}


	function send(res:ServerResponse, status:Int, ?body:Dynamic) {
		res.statusCode = status;
		if( body==null )
			res.end();
		else {
			res.setHeader("Content-Type", "application/json");
			res.end( haxe.Json.stringify(body) );
		}
	}

	inline function makeError(id:Dynamic, code:Int, message:String) : Dynamic {
		return { jsonrpc:"2.0", id:id, error:{ code:code, message:message } };
	}


	/** Calls `reply` exactly once, with null if the message is a notification **/
	function onMessage(msg:Dynamic, reply:Dynamic->Void) {
		if( msg.id==null ) {
			reply(null);
			return;
		}

		inline function _result(r:Dynamic) reply({ jsonrpc:"2.0", id:msg.id, result:r });

		switch (msg.method:String) {
			case "initialize":
				var asked : String = msg.params==null ? null : msg.params.protocolVersion;
				_result({
					protocolVersion: PROTOCOL_VERSIONS.contains(asked) ? asked : PROTOCOL_VERSIONS[0],
					capabilities: { tools:{} },
					serverInfo: { name:"ldtk", version:Const.getAppVersionStr(true) },
					instructions: AgentTools.INSTRUCTIONS,
				});

			case "ping":
				_result({});

			case "tools/list":
				_result({ tools:AgentTools.DEFINITIONS });

			case "tools/call":
				App.ME.requestCpu(); // updates are throttled when the window isn't focused
				var name : String = msg.params.name;
				var t = haxe.Timer.stamp();
				tools.call(name, msg.params.arguments==null ? {} : msg.params.arguments, (content, isError)->{
					App.LOG.add("agent", '$name ${isError ? "FAILED" : "ok"} (${M.round((haxe.Timer.stamp()-t)*1000)}ms)');
					_result({ content:content, isError:isError });
				});

			case _:
				reply( makeError(msg.id, -32601, "Unknown method "+msg.method) );
		}
	}
}

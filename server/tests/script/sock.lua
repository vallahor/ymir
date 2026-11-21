-- The script library's sock: the failures that need no peer. A round trip with a peer is the
-- Zig test "script library: sock sends and receives lines, times out, ends and closes".
print("missing", sock.connect("sock_none.sock"))
local none, why = sock.connect(("a"):rep(300))
print("long", none, why:match(": (%w+)$"))
print("no path", pcall(sock.connect))
print("type", type(sock.connect))

"""Dragon Leap MCP server (stdio, JSON-RPC 2.0, no dependencies).

Tools: status, doctor, on, road, roads, layer, layers, relay_add, warp (alias of layer), off, routes, route_rule, route_propose.
Tailnet (dragond and dragonplane, see tailnet.py): tailnet_status, tailnet_doctor, tailnet_netmap, tailnet_ping, tailnet_devices, acl_get,
derp_map (read) and exit_propose, routes_propose, acl_propose (propose only). Approving, rejecting, revoking, applying and
up/down are the user's, so they are not tools here.
"""

import json
import sys

from . import core, routes

PROTOCOL = "2025-06-18"

TOOLS = [
    {"name": "status", "description": "What this Mac's internet is doing right now: chosen exit, active exit, health in one word plus detail, home-lan tunnel. Instant; no network traffic.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "doctor", "description": "Slow, thorough check (10-20 s): DNS, TLS to AI API hosts, an upload, packet size, conflicts with other VPNs/Tailscale; ends with a verdict and a fix. Use before blaming the network.",
     "inputSchema": {"type": "object", "properties": {"deep": {"type": "boolean", "description": "also a 1.5 MB upload (skipped on metered networks)"}}}},
    {"name": "on", "description": "Go out through an exit (e.g. home, office), optionally by a road (direct; a relay such as oracle; or another exit carrying this one, e.g. office = this exit inside the office tunnel) and with a layer on top (WARP or another from layers, carried inside the exit; off for none). Left out: the road last used with that exit, the layer as it is. Interrupts in-flight connections on this Mac, including other agents' requests: only when asked.",
     "inputSchema": {"type": "object", "required": ["exit"], "properties": {
         "exit": {"type": "string"}, "road": {"type": "string"}, "layer": {"type": "string"},
         "warp": {"type": "boolean", "description": "older form of layer: true = warp, false = off"}}}},
    {"name": "road", "description": "Change only the road to the current exit: direct, a relay (oracle), or another exit to carry it (office). Reconnects once: only when asked.",
     "inputSchema": {"type": "object", "required": ["road"], "properties": {"road": {"type": "string"}}}},
    {"name": "roads", "description": "Every road to every exit with its last measured round trip and loss (end_to_end false = only to the first hop), the current one, and why a road is unavailable. Instant.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "relay_add", "description": "Register a UDP relay (a forwarder in front of an exit's endpoint): adds a road named after it to that exit. Doesn't switch anything.",
     "inputSchema": {"type": "object", "required": ["name", "endpoint", "exit"], "properties": {
         "name": {"type": "string"}, "endpoint": {"type": "string", "description": "host:port"}, "exit": {"type": "string"}}}},
    {"name": "layer", "description": "Put a layer on top of the current exit (sites see the layer's address instead of the exit's), or \"off\". Names from the layers tool. Not on a tunnel road (three deep). Reconnects once: only when asked.",
     "inputSchema": {"type": "object", "required": ["layer"], "properties": {"layer": {"type": "string"}}}},
    {"name": "layers", "description": "Every layer set up (WARP, others), which one is on, and each one's last round trip, loss, upload and download on top of the current exit and road, and why one is unavailable. Instant.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "warp", "description": "Alias of layer: WARP on or off on top of the current exit (sites see Cloudflare's address instead of the exit's). Reconnects once: only when asked.",
     "inputSchema": {"type": "object", "required": ["on"], "properties": {"on": {"type": "boolean"}}}},
    {"name": "off", "description": "Direct connection (no exit). Stays off until someone picks an exit.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "routes", "description": "What skips the exit and why: rules, proposals waiting for the user, and measured direct-vs-exit TCP connect times per network (ASN) on the network the Mac is on now. Instant. Use it to judge which destinations would be faster direct.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "route_rule", "description": "Add or remove a rule sending a domain (example.com; that exact name and www. only, so give each hostname in full), IPv4 range (1.2.3.0/24) or network (AS64500) direct instead of through the exit. Reconnects the exit for 1-2 s. Only when the user asked; otherwise use route_propose.",
     "inputSchema": {"type": "object", "required": ["op", "rule"], "properties": {
         "op": {"type": "string", "enum": ["add", "remove"]}, "rule": {"type": "string"}, "why": {"type": "string"}, "by": {"type": "string"}}}},
    {"name": "route_propose", "description": "Suggest a rule; the user approves or dismisses it in the app's panel. Give the evidence in why (e.g. 'direct 18 ms, exit 420 ms over 2 days').",
     "inputSchema": {"type": "object", "required": ["rule", "why"], "properties": {
         "rule": {"type": "string"}, "why": {"type": "string"}, "by": {"type": "string"}, "here": {"type": "boolean", "description": "only on the current network"}}}},
    {"name": "tailnet_status", "description": "This device's tailnet (dragond): state, health in one word, the failing layer (engine, auth, control, derp, dns, path) with a suggested fix, and whether peers are reached directly or through a relay. Instant; read failing_layer and path first.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "tailnet_doctor", "description": "Slow, thorough tailnet check (10-20 s): runs every probe now and ends with a verdict and a fix. Use before blaming the tailnet.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "tailnet_netmap", "description": "Peers this device can see (name, addresses, online, direct or relay path). With source plane: every device in the tailnet from the control plane, with who can reach it. Instant.",
     "inputSchema": {"type": "object", "properties": {"source": {"type": "string", "enum": ["local", "plane"]}, "account": {"type": "string", "description": "plane source only"}}}},
    {"name": "tailnet_ping", "description": "Ping a peer (name or tailnet IP): returns whether the path is direct or through a relay, and the round trip. Sends a few packets.",
     "inputSchema": {"type": "object", "required": ["peer"], "properties": {"peer": {"type": "string"}}}},
    {"name": "tailnet_devices", "description": "Devices registered on the control plane: id, name, account, addresses, online, last seen, tags, routes. Instant.",
     "inputSchema": {"type": "object", "properties": {"account": {"type": "string"}}}},
    {"name": "acl_get", "description": "The tailnet access policy now in force (typed rules, default deny), who last changed it, and any proposals waiting for the user. Instant.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "derp_map", "description": "The relay (DERP) regions this tailnet uses. Instant.",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "exit_propose", "description": "Suggest using a peer as this device's exit node (name, IP, or none); the user approves or rejects it with `dragonctl approve`. Nothing changes until then. Give the evidence in why.",
     "inputSchema": {"type": "object", "required": ["peer", "why"], "properties": {"peer": {"type": "string"}, "why": {"type": "string"}, "by": {"type": "string"}}}},
    {"name": "routes_propose", "description": "Suggest this device advertise a subnet (CIDR, e.g. 192.0.2.0/24) to the tailnet; the user approves or rejects it. Nothing changes until then.",
     "inputSchema": {"type": "object", "required": ["cidr", "why"], "properties": {"cidr": {"type": "string"}, "why": {"type": "string"}, "by": {"type": "string"}}}},
    {"name": "acl_propose", "description": "Suggest a new access policy (the typed policy object from acl_get: groups, tag_owners, rules; default deny). Stored, not applied: the user approves it. Give the reason in why.",
     "inputSchema": {"type": "object", "required": ["policy", "why"], "properties": {"policy": {"type": "object"}, "why": {"type": "string"}, "by": {"type": "string"}}}},
]


def call(name, args):
    if name == "status":
        return core.status()
    if name == "doctor":
        from . import probes
        return probes.diagnose(deep=bool(args.get("deep")))
    if name == "on":
        if args.get("road") is None and args.get("warp") is None and args.get("layer") is None and args["exit"] not in core.roads():
            return core.set_exit(args["exit"])
        return core.select(args["exit"], args.get("road"), args.get("warp"), args.get("layer"))
    if name == "road":
        return core.select(road=args["road"])
    if name == "roads":
        return core.roads_report()
    if name == "relay_add":
        return core.add_relay(args["name"], args["endpoint"], args["exit"])
    if name == "layer":
        return core.select(layer=args["layer"])
    if name == "layers":
        return {"selection": core.selection(), "layers": core.layers()}
    if name == "warp":
        return core.select(layer="warp" if args["on"] else "off")
    if name == "off":
        return core.set_exit("none")
    if name == "routes":
        return routes.report()
    if name == "route_rule":
        by = args.get("by", "agent")
        return routes.add(args["rule"], by, args.get("why")) if args["op"] == "add" else routes.remove(args["rule"])
    if name == "route_propose":
        return routes.propose(args["rule"], args["why"], args.get("by", "agent"), bool(args.get("here")))
    if name in TAILNET_TOOLS:
        from . import tailnet
        return call_tailnet(tailnet, tailnet.load_config(), name, args)
    raise ValueError(f"unknown tool {name}")


TAILNET_TOOLS = ("tailnet_status", "tailnet_doctor", "tailnet_netmap", "tailnet_ping", "tailnet_devices", "acl_get", "derp_map",
                 "exit_propose", "routes_propose", "acl_propose")


def call_tailnet(tn, cfg, name, args):
    try:
        if name == "tailnet_status":
            return tn.op_status(cfg)
        if name == "tailnet_doctor":
            return tn.op_doctor(cfg)
        if name == "tailnet_netmap":
            return tn.op_netmap(cfg, args.get("source", "local"), args.get("account"))
        if name == "tailnet_ping":
            return tn.op_ping(cfg, args["peer"])
        if name == "tailnet_devices":
            return tn.op_devices(cfg, args.get("account"))
        if name == "acl_get":
            return dict(tn.op_acl_get(cfg), proposals=tn.op_acl_proposals(cfg).get("proposals", []))
        if name == "derp_map":
            return tn.op_derp_map(cfg)
        if name == "exit_propose":
            return tn.op_propose(cfg, "exit", args["peer"], args["why"], args.get("by", "agent"))
        if name == "routes_propose":
            return tn.op_propose(cfg, "routes", args["cidr"], args["why"], args.get("by", "agent"))
        return tn.op_acl_propose(cfg, args["policy"], args["why"], args.get("by", "agent"))
    except tn.TailnetError as e:
        raise ValueError(f"{e} (layer: {e.layer})" + (f"; fix: {e.fix}" if e.fix else ""))


def handle(req):
    m, rid = req.get("method"), req.get("id")
    if m == "initialize":
        return {"protocolVersion": req.get("params", {}).get("protocolVersion", PROTOCOL),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "dragon-leap", "version": "0.2.0"},
                "instructions": "Network status and control for this Mac. Read status first; run doctor before blaming the network; only switch exits when asked. For the tailnet read tailnet_status (failing_layer, path) first; change it only by proposing (exit_propose, routes_propose, acl_propose): the user approves."}
    if m == "tools/list":
        return {"tools": TOOLS}
    if m == "tools/call":
        p = req.get("params", {})
        try:
            res = call(p.get("name"), p.get("arguments") or {})
            return {"content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False, indent=1)}]}
        except Exception as e:
            return {"content": [{"type": "text", "text": f"error: {e}"}], "isError": True}
    if m == "ping":
        return {}
    if rid is None:
        return None
    raise LookupError(m)


def main():
    for line in sys.stdin:
        try:
            req = json.loads(line)
        except ValueError:
            continue
        try:
            res = handle(req)
            if req.get("id") is None:
                continue
            msg = {"jsonrpc": "2.0", "id": req["id"], "result": res}
        except LookupError as e:
            msg = {"jsonrpc": "2.0", "id": req.get("id"), "error": {"code": -32601, "message": f"method not found: {e}"}}
        sys.stdout.write(json.dumps(msg) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()

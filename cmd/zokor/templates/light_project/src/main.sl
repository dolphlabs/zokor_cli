// Read configuration once, use it as router state, and serve until SIGTERM.
import "zokor";
import "platform/config" as config;

let cfg = zokor.load_config();
let settings = config.settings_from(cfg);
guard let _ok = zokor.check(cfg) else |e| {
    println(e);
    exit(2);
}
let r = zokor.new_router(settings);
r.health();
let served = zokor.listen_and_serve_with(r, settings.port, settings.server);
guard let _done = served else {
    exit(1);
}

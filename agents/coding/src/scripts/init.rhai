try {
    mutation::init_seed();
} catch (err) {
    if !(type_of(err) == "string" && err.starts_with("UNAVAILABLE:")) {
        throw err;
    }
}
vars::set_scoped("glob_ignored", args.glob_ignored, "visible", "persisted", ["client"]);
vars::set_scoped("git_available", args.git_available, "invisible", "persisted", ["client"]);
vars::set_scoped("rg_available", args.rg_available, "invisible", "persisted", ["client"]);
if args.excluded_tools.len() > 0 {
    session::exclude_tools(args.excluded_tools);
}
if args.agent_docs.len() > 0 {
    try {
        refs::mount_host(args.agent_docs);
    } catch (err) {}
}

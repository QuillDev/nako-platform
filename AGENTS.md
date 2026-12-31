# Working on Nako Platform

Code that calls an operating system or browser belongs here. Drawing belongs in Nako Renderer, and the app API and build targets in Nako Native. Nothing here may depend on a renderer or a UI kit: a window hands out its native handle, and the caller draws.

Keep each window backend in its own package under `window/`, so an app links only what it uses. Shared events go in `window/input`.

Keep the library free of private data, application-specific behavior and local paths. Use Blood 0.0.27 and run `blood check` and `blood test`. Distinguish a cross-build from running on the target.

## Platform entry point for the Terrocotta IDE capability example.
##
## This is the example's authority boundary: it grants access only to the IDE
## directory and the clipboard, configures the window, and hands lifecycle
## callbacks to Terrocotta's Program adapter.
app [Model, Msg, program] {
	rr: platform "https://github.com/lukewilliamboswell/roc-ray/releases/download/0.14.0/default-FVprsBFbDLgQMWXEvpcuwJTuakRAeq1dV6jcfG71n8B8.tar.zst",
	tc: "../../package/main.roc",
}

import rr.App as RayApp
import tc.Program

import App

Model : Program.State(App.Model, App.Msg)

Msg : App.Msg

configure : List(Str) -> RayApp.Config
configure = |_args| {
	title: "Terrocotta IDE",
	size: { width: 1280, height: 800 },
	resizing: Resizable,
	exit_key: NoExitKey,
	permissions: [
		Directory({ path: "examples/ide", mode: ReadWrite }),
		ClipboardRead,
		ClipboardWrite,
	],
	default_font: FontFile({ path: "examples/ide/assets/Inter-Regular.ttf", size: 36 }),
	output_dir: "captures",
	frame_pacing: Uncapped,
}

program = Program.new(configure, App.init!, App.update!, App.view)

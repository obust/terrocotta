## Top-level state, message routing, and view composition for the IDE example.
##
## Feature modules keep their own state and emit local actions. This module is
## the integration boundary which routes those actions between siblings; for
## example, an Explorer OpenFile action becomes an Editor message.
import rr.Font
import rr.App as RayApp
import rr.Assets
import rr.Capture
import rr.Devices
import tc.Element exposing [box, map, style]
import tc.Event
import tc.Program exposing [View]

import ui/CommandPalette
import ui/Editor
import ui/Explorer
import ui/StatusBar
import ui/Topbar
import Theme

App := [].{
	Model : {
		explorer : Explorer.Model,
		editor : Editor.Model,
		font : Font,
		command_palette : CommandPalette.Model,
	}

	Msg : [
		TopbarMessage(Topbar.Msg),
		ExplorerMessage(Explorer.Msg),
		EditorMessage(Editor.Msg),
		CommandPaletteMessage(CommandPalette.Msg),
	]

	theme = Theme.theme

	workspace_dir = "examples/ide/workspace"
	assets_path = "examples/ide/assets"

	init! : RayApp.InitCallback(
		Model,
		[
			PermissionDenied,
			PathInvalid,
			InvalidName,
			NotFound,
			NotADirectory,
			AccessRefused,
			OpenFailed,
			Unavailable,
			ReadFailed,
			Busy,
			TooLarge,
			NotUtf8,
			NoSpace,
			WriteFailed,
			AssetPathInvalid,
			AssetNotFound,
			AssetReadFailed,
			FontLoadFailed,
			RootNotFound,
			RootNotDirectory,
			RootUnreadable,
			ManifestMissing,
			ManifestUnreadable,
			ManifestMalformed,
			AssetSetMismatch,
			SchemaMismatch,
			ContentVersionMismatch,
			ContentHashMismatch,
			TextureLoadFailed,
			ResourceLimit,
		],
	)
	init! = |io| {
		if io.read_args!().contains("--capture") {
			capture_recording = Capture.recording({
				path: "ide.png",
				format: Png,
				limit: Frames(1),
				scale: Full,
				timing: FixedStep,
			}) ? |_| Exit(1)
			_ = io.capture().start!(capture_recording) ? |_| Exit(1)
		}
		workspace = io.files().open_dir!(workspace_dir)?
		read_workspace = io.files().open_dir_read!(workspace_dir)?
		font = io.load_default_font!()?
		assets = Assets.open!(io.files().open_dir_read!(assets_path)?, IgnoreManifest)?
		explorer = Explorer.init!(read_workspace, assets)?
		editor = Editor.init!(workspace, io.clipboard(), assets, "index.html")?
		Ok({ explorer, editor, font, command_palette: CommandPalette.init })
	}

	update! : Model, Msg, RayApp.Io, RayApp.Input(Msg) => Model
	update! = |model, message, _io, input| match message {
		TopbarMessage(ShowCommands) => { ..model, command_palette: CommandPalette.update(model.command_palette, ShowCommandPalette).model }
		ExplorerMessage(explorer_message) => {
			{ model: explorer, action } = Explorer.update(model.explorer, explorer_message)
			next = { ..model, explorer }
			match action {
				NoAction => next
				OpenFile(path) => execute_command!(next, OpenFile(path), input)
			}
		}
		EditorMessage(editor_message) => update_editor!(model, editor_message, input)
		CommandPaletteMessage(palette_message) => handle_command_palette!(model, palette_message, input)
	}

	execute_command! : Model, CommandPalette.Command, RayApp.Input(Msg) => Model
	execute_command! = |model, command, input| match command {
		ShowCommandPalette => { ..model, command_palette: CommandPalette.update(model.command_palette, ShowCommandPalette).model }
		FindFile => { ..model, command_palette: CommandPalette.update(model.command_palette, ShowFileFinder).model }
		ShowKeyboardShortcuts => { ..model, command_palette: CommandPalette.update(model.command_palette, ShowKeybinds).model }
		CloseActiveEditor => update_editor!(model, CloseActive, input)
		SaveFile => update_editor!(model, SaveActive, input)
		OpenFile(path) => update_editor!(model, Open(path), input)
		Copy | Paste | Undo | Redo => model
	}

	handle_command_palette! : Model, CommandPalette.Msg, RayApp.Input(Msg) => Model
	handle_command_palette! = |model, message, input| {
		{ model: command_palette, action } = CommandPalette.update(model.command_palette, message)
		next = { ..model, command_palette }
		match action {
			NoAction => next
			Run(command) => execute_command!(next, command, input)
		}
	}

	update_editor! : Model, Editor.Msg, RayApp.Input(Msg) => Model
	update_editor! = |model, message, input| {
		editor = Editor.update!(model.editor, message, input, |editor_message| EditorMessage(editor_message))
		{ ..model, editor }
	}

	view : Model -> View(Msg)
	view = |model| {
		content = [
			Topbar.view(CommandPalette.shortcut_for(ShowCommandPalette)) |> map(|message| TopbarMessage(message)),
			box(
				{ style: |_| style.direction(Row) },
				[
					Explorer.view(model.explorer, Editor.active_path(model.editor)) |> map(|message| ExplorerMessage(message)),
					Explorer.splitter(model.explorer) |> map(|message| ExplorerMessage(message)),
					Editor.view(model.editor) |> map(|message| EditorMessage(message)),
				],
			),
			StatusBar.view(model.editor),
		]
		children = content.append(CommandPalette.view(model.font, model.explorer.tree, model.explorer.icons, model.command_palette) |> map(|message| CommandPaletteMessage(message)))
		box(
			{
				style: |_| style.direction(Col).background(theme.palette.surface.base.fill).font_family(model.font).font_size(14).font_color(theme.palette.surface.base.content),
				events: [OnInput(Box.box(shortcut_messages))],
			},
			children,
		)
	}

}

shortcut_messages : Devices.Snapshot, Event.InputContext -> List(App.Msg)
shortcut_messages = |input, _context| CommandPalette.commands_for_input(input).map(|command| CommandPaletteMessage(Execute(command)))

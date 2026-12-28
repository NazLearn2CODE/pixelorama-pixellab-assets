extends AcceptDialog
## "Drive clips": lists the clips in one Google Drive folder and opens them.
## Saving with Pixelorama's normal Save sends a clip back (see DriveSync.gd).

const Sync := preload("DriveSync.gd")

var sync: Node = Sync.new()
var files: Array = []
var _list_id := 0

var status_label := Label.new()
var code_box := VBoxContainer.new()
var code_label := Label.new()
var page_button := Button.new()
var scroll := ScrollContainer.new()
var list := VBoxContainer.new()
var refresh_button := Button.new()
var setup_button := Button.new()
var sign_in_button := Button.new()
var sign_out_button := Button.new()
var file_dialog := FileDialog.new()
var _page := ""
var _busy := false


func _init() -> void:
	title = "Drive clips"
	size = Vector2i(640, 540)
	min_size = Vector2i(500, 400)
	ok_button_text = "Close"


func _ready() -> void:
	add_child(sync)
	var main := VBoxContainer.new()
	add_child(main)
	status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	main.add_child(status_label)
	code_label.add_theme_font_size_override("font_size", 36)
	code_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	code_box.add_child(code_label)
	page_button.text = "Open the Google page"
	page_button.custom_minimum_size.y = 44
	page_button.pressed.connect(func() -> void: OS.shell_open(_page))
	code_box.add_child(page_button)
	code_box.hide()
	main.add_child(code_box)
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.scroll_deadzone = 12
	list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	scroll.add_child(list)
	main.add_child(scroll)
	var row := HBoxContainer.new()
	main.add_child(row)
	for pair: Array in [[refresh_button, "Refresh", refresh], [sign_in_button, "Sign in", _sign_in],
			[sign_out_button, "Sign out", _sign_out],
			[setup_button, "Load setup file", _pick_setup]]:
		pair[0].text = pair[1]
		pair[0].custom_minimum_size.y = 44
		pair[0].size_flags_horizontal = Control.SIZE_EXPAND_FILL
		pair[0].pressed.connect(pair[2])
		row.add_child(pair[0])
	file_dialog.file_mode = FileDialog.FILE_MODE_OPEN_FILE
	file_dialog.access = FileDialog.ACCESS_FILESYSTEM
	file_dialog.use_native_dialog = Global.use_native_file_dialogs
	file_dialog.add_to_group(&"FileDialogs")
	file_dialog.file_selected.connect(_on_setup_picked)
	add_child(file_dialog)
	sync.status.connect(_set_status)
	sync.changed.connect(_update)
	_update()


func menu_item_clicked() -> void:
	theme = Global.control.theme  # a plain Node above us stops the app's theme
	popup_centered_clamped(Vector2i(640, 540))
	_update()
	if sync.api.signed_in():
		refresh()
	elif not sync.has_setup():
		_set_status("Drive is not set up yet. Tap Load setup file.")
	elif not code_box.visible:
		_set_status("Tap Sign in to connect your Google Drive.")


func _set_status(text: String, is_error := false) -> void:
	status_label.text = text
	if is_error:
		status_label.add_theme_color_override("font_color", Color.ORANGE_RED)
	else:
		status_label.remove_theme_color_override("font_color")


func _update() -> void:
	var is_in: bool = sync.api.signed_in()
	if not sync.signing_in:
		code_box.hide()
	if not is_in:
		files = []
	refresh_button.visible = is_in
	sign_out_button.visible = is_in
	sign_in_button.visible = sync.has_setup() and not is_in
	setup_button.visible = not is_in
	_fill_list()


func _fill_list() -> void:
	for child in list.get_children():
		list.remove_child(child)
		child.queue_free()
	for file: Dictionary in files:
		var button := Button.new()
		button.text = str(file.name).get_basename()
		if sync.is_waiting(str(file.id)):
			button.text += "   (your edit is not on Drive yet)"
		button.alignment = HORIZONTAL_ALIGNMENT_LEFT
		button.clip_text = true
		button.custom_minimum_size.y = 48
		button.mouse_filter = Control.MOUSE_FILTER_PASS  # lets a finger scroll the list
		button.disabled = _busy
		button.pressed.connect(_open.bind(file))
		list.add_child(button)


func refresh() -> void:
	_list_id += 1
	var id := _list_id
	_set_status("Looking at Drive ...")
	var res: Dictionary = await sync.api.list_clips(sync, sync.folder_id)
	if id != _list_id:
		return
	if not res.ok:
		if sync.api.sign_in_lost:
			sync.api.sign_in_lost = false
			sync.save_config()
			_update()
		_set_status("Drive cannot be read: %s" % res.error, true)
		return
	files = res.files
	_fill_list()
	_set_status("No clips in the Drive folder." if files.is_empty()
			else "Tap a clip to open it. The normal Save sends it back to Drive.")
	if not sync.waiting_ids().is_empty():
		sync.sync()


func _open(file: Dictionary) -> void:
	_set_busy(true)
	_set_status("Opening %s ..." % str(file.name).get_basename())
	var problem: String = await sync.open_clip(file)
	_set_busy(false)
	if problem.is_empty():
		_set_status("")
		hide()
	else:
		_set_status(problem, true)


func _set_busy(busy: bool) -> void:
	_busy = busy
	for button: Button in list.get_children() + [refresh_button, sign_out_button]:
		button.disabled = busy


func _sign_in() -> void:
	_set_status("Asking Google for a code ...")
	await sync.sign_in(_show_code)
	if sync.api.signed_in():
		refresh()  # else the window stays empty after coming back from Google


func _show_code(code: String, page: String) -> void:
	_page = page
	code_label.text = code
	DisplayServer.clipboard_set(code)
	code_box.show()
	_set_status("Open the Google page and enter this code. It is already copied, "
			+ "so you can paste it. Then come back here.")


func _sign_out() -> void:
	sync.sign_out()
	_set_status("Signed out on this tablet. Your clips stay here and on Drive.")


func _pick_setup() -> void:
	file_dialog.popup_centered_clamped(Vector2i(600, 450))


func _on_setup_picked(path: String) -> void:
	var problem: String = sync.use_setup(FileAccess.get_file_as_string(path))
	if problem.is_empty():
		_set_status("Setup loaded. Now tap Sign in.")
	else:
		_set_status(problem, true)

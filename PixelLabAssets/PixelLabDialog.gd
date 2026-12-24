extends AcceptDialog
## PixelLab asset browser — hierarchical drill-down across folders, categories,
## assets, states, and per-animation directions; every list is sorted
## alphabetically and filtered by a Pixelorama-style fuzzy search box; pulls
## native-dimension PNG frames into Pixelorama projects or sheet layers, and
## saves edits back.

const API := preload("res://src/Extensions/PixelLabAssets/PixelLabAPI.gd")
const Util := preload("res://src/Extensions/PixelLabAssets/PixelLabUtil.gd")
const GIFExporter := preload("res://addons/gdgifexporter/exporter.gd")
const MedianCutQuantization := preload("res://addons/gdgifexporter/quantization/median_cut.gd")
const CONFIG_PATH := "user://pixellab.cfg"
const CATEGORIES := ["characters", "objects"]
const MAX_UPLOAD_SIZE := 256
const THUMB_SIZE := 48
const SCROLL_DEADZONE := 12.0
const SCROLL_DECEL := 8.0
const SCROLL_MIN_VELOCITY := 15.0
const DOUBLE_TAP_MS := 400
const KB_PROBE_DELAY := 0.35  # seconds between keyboard-height checks
const KB_PROBES := 3  # checks before forcing a hide + show reset
const KB_RESET_DELAY := 0.25

enum NavLevel { FOLDERS, CATEGORIES, ASSETS, STATES, ANIMATIONS }

var api: RefCounted
var _busy := false
var _list_generation := 0
var _thumbnails_pending := 0
var _selected_tag := ""
var _state_name_cache := {}  # asset id -> state name (session lifetime)
var _detail_cache := {}  # "<category>:<id>" -> detail Dictionary
var _data_by_category := {"characters": [], "objects": []}
var _totals_by_category := {"characters": 0, "objects": 0}
var _has_folders := false
var _nav_level: NavLevel = NavLevel.CATEGORIES
var _current_folder := "__all__"
var _current_folder_label := ""
var _current_category := "characters"
var _current_asset_group := {}
var _current_state := {}
var _skipped_states_level := false
var _state_leaves: Array = []  # sorted leaves of the open state (re-filter source)
var _state_asset_id := ""
var _state_asset_name := ""
var _state_state_name := ""
var _query_by_level := {}  # NavLevel -> search text typed on that level
var _syncing_query := false
var _rows_hidden := 0
var _status_is_search := false
var _thumb_cache := {}  # preview url md5 -> ImageTexture (session)
var _touch_pressed := false
var _touch_dragging := false
var _touch_start_pos := Vector2.ZERO
var _touch_last_y := 0.0
var _touch_last_msec := 0
var _touch_press_index := -1
var _scroll_velocity := 0.0
var _scroll_decelerating := false
var _last_tap_index := -1
var _last_tap_msec := 0
var _kb_watch_id := 0  # bumping it cancels the keyboard watch already running
var _keyboard_requests := 0  # keyboard show requests issued by the watch
var _keyboard_resets := 0  # hide + show resets issued by the watch

@onready var back_button: Button = %BackButton
@onready var breadcrumb_label: Label = %Breadcrumb
@onready var refresh_button: Button = %Refresh
@onready var key_toggle_button: Button = %KeyToggle
@onready var key_row: HBoxContainer = %KeyRow
@onready var secret_key_edit: LineEdit = %SecretKey
@onready var save_key_button: Button = %SaveKey
@onready var search_edit: LineEdit = %Search
@onready var asset_list: ItemList = %Assets
@onready var status_label: Label = %Status
@onready var action_row: HBoxContainer = %ActionRow
@onready var pull_animation_button: Button = %PullAnimation
@onready var pull_sheet_button: Button = %PullSheet
@onready var save_tag_option: OptionButton = %SaveTag
@onready var save_back_button: Button = %SaveBack
@onready var undo_button: Button = %UndoSave
@onready var more_toggle_button: Button = %MoreToggle
@onready var more_row: HBoxContainer = %MoreRow
@onready var save_all_button: Button = %SaveAll
@onready var publish_button: Button = %PublishGif
@onready var upload_button: Button = %UploadFrame


func _ready() -> void:
	set_process(false)
	api = API.new()
	_load_config()
	secret_key_edit.secret = true
	secret_key_edit.text_changed.connect(_on_key_edited)
	save_key_button.pressed.connect(_on_save_key_pressed)
	key_toggle_button.toggled.connect(func(pressed: bool) -> void: key_row.visible = pressed)
	more_toggle_button.toggled.connect(func(pressed: bool) -> void: more_row.visible = pressed)
	back_button.pressed.connect(_on_back_pressed)
	refresh_button.pressed.connect(_refresh)
	search_edit.text_changed.connect(_on_search_edited)
	for edit: LineEdit in [search_edit, secret_key_edit]:
		edit.focus_entered.connect(_on_text_edit_focus_entered.bind(edit))
		edit.editing_toggled.connect(_on_text_edit_editing_toggled.bind(edit))
		edit.gui_input.connect(_on_text_edit_gui_input.bind(edit))
	asset_list.gui_input.connect(_on_asset_list_gui_input)
	asset_list.item_activated.connect(_on_asset_item_activated)
	pull_animation_button.pressed.connect(_on_pull_animation_pressed)
	pull_sheet_button.pressed.connect(_on_pull_sheet_pressed)
	save_back_button.pressed.connect(_on_save_back_pressed)
	save_all_button.pressed.connect(_on_save_all_pressed)
	undo_button.pressed.connect(_on_undo_pressed)
	publish_button.pressed.connect(_on_publish_gif_pressed)
	upload_button.pressed.connect(_on_upload_pressed)
	save_tag_option.item_selected.connect(
			func(i: int) -> void: _selected_tag = save_tag_option.get_item_text(i))
	visibility_changed.connect(_on_visibility_changed)
	_update_nav_controls()
	_update_action_buttons()
	_refresh_save_tags()
	_set_status("Paste your pixellab.ai secret key (from pixellab.ai/account), then Refresh.")


func _on_visibility_changed() -> void:
	if not visible:
		return
	_refresh_save_tags()


## Save-back targets live in project metadata (set at pull time). Repopulate
## the tag picker from the CURRENT project every time the dialog opens.
func _refresh_save_tags() -> void:
	save_tag_option.clear()
	var project: Variant = Global.current_project
	undo_button.disabled = _busy or project == null or not project.has_meta("pixellab_undo")
	publish_button.disabled = _busy or project == null or project.is_empty()
	save_back_button.disabled = true
	save_all_button.disabled = true
	if project == null or not project.has_meta("pixellab_source"):
		return
	var source: Dictionary = project.get_meta("pixellab_source")
	var map: Dictionary = source.get("map", {})
	var tags_found := 0
	var restore_index := -1
	for tag in project.animation_tags:
		if map.has(tag.name) and not str(map[tag.name]).is_empty():
			save_tag_option.add_item(tag.name)
			var idx := save_tag_option.item_count - 1
			if tag.name == _selected_tag:
				save_tag_option.select(idx)
				restore_index = idx
			tags_found += 1
	if restore_index >= 0:
		save_tag_option.select(restore_index)
	var has_jobs: bool = not Util.collect_save_jobs(project.animation_tags, map).is_empty() \
			or Util.has_mapped_rotations(project.animation_tags, map)
	save_back_button.disabled = _busy or tags_found == 0
	save_all_button.disabled = _busy or not has_jobs


func _load_config() -> void:
	var config := ConfigFile.new()
	if config.load(CONFIG_PATH) == OK:
		api.secret_key = config.get_value("pixellab", "secret_key", "")
		if not api.secret_key.is_empty():
			secret_key_edit.text = api.secret_key
	var has_key: bool = not api.secret_key.is_empty()
	key_row.visible = not has_key
	key_toggle_button.button_pressed = not has_key


func _save_config() -> void:
	var config := ConfigFile.new()
	config.set_value("pixellab", "secret_key", api.secret_key)
	config.save(CONFIG_PATH)


func _on_key_edited(_text: String) -> void:
	api.secret_key = secret_key_edit.text.strip_edges()


func _on_save_key_pressed() -> void:
	_on_key_edited(secret_key_edit.text)
	if api.secret_key.is_empty():
		_set_status("Key is empty.", true)
		return
	_save_config()
	var balance = await api.get_balance(self)
	if balance.ok and balance.json is Dictionary:
		var credits: Variant = balance.json.get("credits", {})
		# v2 shape: credits is {type: "usd", usd: <float>}
		var credits_text := str(credits.get("usd", credits)) if credits is Dictionary else str(credits)
		key_row.visible = false
		key_toggle_button.button_pressed = false
		_set_status("Key saved. Balance: %s USD" % credits_text)
	else:
		_set_status("Key saved, but balance check failed: %s" % balance.error, true)


func _set_status(text: String, is_error := false) -> void:
	_status_is_search = false
	if is_error:
		status_label.add_theme_color_override("font_color", Color.ORANGE_RED)
	else:
		status_label.remove_theme_color_override("font_color")
	status_label.text = text


func _set_busy(busy: bool) -> void:
	_busy = busy
	if busy and search_edit.has_focus():
		search_edit.release_focus()  # one hide now, no keyboard popping back when busy ends
	search_edit.editable = not busy
	for button: Button in [refresh_button, upload_button, save_key_button,
			key_toggle_button, more_toggle_button]:
		button.disabled = busy
	if busy:
		for button: Button in [back_button, pull_animation_button, pull_sheet_button,
				save_back_button, save_all_button, undo_button, publish_button]:
			button.disabled = true
	else:
		_update_nav_controls()
		_update_action_buttons()
		_refresh_save_tags()


func _update_nav_controls() -> void:
	_update_breadcrumb()
	back_button.disabled = _busy or (_nav_level == NavLevel.FOLDERS) \
			or (_nav_level == NavLevel.CATEGORIES and not _has_folders)
	action_row.visible = (_nav_level == NavLevel.ANIMATIONS)


func _update_breadcrumb() -> void:
	var parts: Array = ["All assets"]
	if _has_folders and _nav_level > NavLevel.FOLDERS \
			and not _current_folder_label.is_empty() and _current_folder != "__all__":
		parts.append(_current_folder_label)
	if _nav_level >= NavLevel.ASSETS:
		parts.append("Characters" if _current_category == "characters" else "Objects")
	if _nav_level >= NavLevel.STATES:
		var raw_aname: Variant = _current_asset_group.get("name")
		var aname := "Asset" if raw_aname == null or str(raw_aname).is_empty() else str(raw_aname)
		parts.append(aname)
	if _nav_level == NavLevel.ANIMATIONS and not _skipped_states_level:
		var raw_st: Variant = _current_state.get("state_name")
		var st_label := "" if raw_st == null else str(raw_st).strip_edges()
		if st_label.is_empty():
			var raw_sn: Variant = _current_state.get("name")
			st_label = "" if raw_sn == null else str(raw_sn).strip_edges()
		if not st_label.is_empty():
			parts.append(st_label)
	breadcrumb_label.text = " > ".join(parts)


func _update_action_buttons() -> void:
	var can_pull := false
	if not _busy and _nav_level == NavLevel.ANIMATIONS:
		var leaf := _selected_asset()
		var kind := str(leaf.get("kind", ""))
		var urls: Variant = leaf.get("frame_urls", [])
		can_pull = (kind == "animation" or kind == "rotations") \
				and urls is Array and not urls.is_empty()
	pull_animation_button.disabled = not can_pull
	pull_sheet_button.disabled = not can_pull


func _list_all_category(category: String) -> Dictionary:
	var items: Array = []
	var total := 0
	var offset := 0
	while true:
		var res = await api.list_assets(self, category, 100, offset)
		if not res.ok:
			return {"ok": false, "items": items, "total": total,
					"error": str(res.get("error", "Listing failed"))}
		var page: Array = res.get("items", [])
		total = int(res.get("total", page.size()))
		items.append_array(page)
		if page.is_empty() or items.size() >= total:
			break
		offset += page.size()
	return {"ok": true, "items": items, "total": total, "error": ""}


func _refresh() -> void:
	if _busy:
		return
	if api.secret_key.is_empty():
		_set_status("Enter your secret key first.", true)
		return
	_list_generation += 1
	asset_list.clear()
	_query_by_level.clear()
	_set_search_text("")
	_set_busy(true)
	_set_status("Loading library...")
	var chars_res := await _list_all_category("characters")
	if not chars_res.ok:
		_set_busy(false)
		_set_status("Listing failed: %s" % chars_res.error, true)
		return
	var objs_res := await _list_all_category("objects")
	_detail_cache.clear()
	_data_by_category["characters"] = chars_res.items
	_totals_by_category["characters"] = chars_res.total
	if objs_res.ok:
		_data_by_category["objects"] = objs_res.items
		_totals_by_category["objects"] = objs_res.total
	else:
		_data_by_category["objects"] = []
		_totals_by_category["objects"] = 0
	var all_items: Array = _data_by_category["characters"] + _data_by_category["objects"]
	var folders: Array = Util.collect_tag_folders(all_items)
	if not folders.is_empty():
		_has_folders = true
		_nav_level = NavLevel.FOLDERS
		_current_folder = ""
		_current_folder_label = ""
	else:
		_has_folders = false
		_nav_level = NavLevel.CATEGORIES
		_current_folder = "__all__"
		_current_folder_label = ""
	_current_category = "characters"
	_current_asset_group = {}
	_current_state = {}
	_skipped_states_level = false
	_set_busy(false)
	_render_current_level()
	_set_status("Loaded %d characters, %d objects." %
			[_data_by_category["characters"].size(), _data_by_category["objects"].size()])


func _reset_touch_scroll(reset_position := false) -> void:
	_touch_pressed = false
	_touch_dragging = false
	_touch_press_index = -1
	_scroll_velocity = 0.0
	_scroll_decelerating = false
	set_process(false)
	if reset_position:
		var vbar := asset_list.get_v_scroll_bar()
		if vbar != null:
			vbar.value = 0.0


func _render_current_level() -> void:
	_reset_touch_scroll(true)
	_last_tap_index = -1
	_list_generation += 1
	var gen := _list_generation
	asset_list.clear()
	_rows_hidden = 0
	_update_nav_controls()
	match _nav_level:
		NavLevel.FOLDERS:
			var all_items: Array = _data_by_category["characters"] + _data_by_category["objects"]
			var folders: Array = Util.collect_tag_folders(all_items)
			for f in folders:
				_add_row("%s  (%d)" % [f["label"], int(f["count"])], {
					"kind": "folder",
					"key": str(f["key"]),
					"label": str(f["label"]),
				})
		NavLevel.CATEGORIES:
			var chars := Util.filter_items_by_folder(_data_by_category["characters"], _current_folder)
			var objs := Util.filter_items_by_folder(_data_by_category["objects"], _current_folder)
			var char_groups := Util.group_assets_for_browser(chars)
			var obj_groups := Util.group_assets_for_browser(objs)
			var char_text := "Characters  (%d)" % char_groups.size() \
					if char_groups.size() == chars.size() \
					else "Characters  (%d, %d states)" % [char_groups.size(), chars.size()]
			var obj_text := "Objects  (%d)" % obj_groups.size() \
					if obj_groups.size() == objs.size() \
					else "Objects  (%d, %d states)" % [obj_groups.size(), objs.size()]
			_add_row(char_text, {"kind": "category", "category": "characters"})
			_add_row(obj_text, {"kind": "category", "category": "objects"})
		NavLevel.ASSETS:
			var filtered := Util.filter_items_by_folder(
					_data_by_category.get(_current_category, []), _current_folder)
			var groups := Util.sort_asset_groups(Util.group_assets_for_browser(filtered))
			for grp in groups:
				var states: Array = grp.get("states", [])
				var label: String = str(grp.get("name", "(unnamed)"))
				if states.size() > 1:
					label = "%s  (%d states)" % [label, states.size()]
				_add_row(label, {"kind": "asset_group", "group": grp},
						str(grp.get("preview_url", "")))
		NavLevel.STATES:
			var states: Array = Util.sort_states(_current_asset_group.get("states", []))
			var pending: Array = []
			for st in states:
				var asset_id := str(st.get("id", ""))
				if _state_name_cache.has(asset_id):
					st["state_name"] = _state_name_cache[asset_id]
				var raw_prev: Variant = st.get("preview_url")
				var preview := "" if raw_prev == null else str(raw_prev)
				var idx := _add_row(_format_state_row(st), {"kind": "state", "item": st}, preview)
				if idx < 0:
					continue  # hidden by the search; fetched when it is shown
				var raw_state: Variant = st.get("state_name")
				var state_label := "" if raw_state == null else str(raw_state)
				var raw_gid: Variant = st.get("group_id")
				var gid := "" if raw_gid == null else str(raw_gid)
				if not state_label.is_empty():
					_state_name_cache[asset_id] = state_label
				elif not gid.is_empty():
					pending.append([idx, st])
			if not pending.is_empty():
				_resort_after_labels(gen, pending)
	_update_action_buttons()
	_search_status()


## Adds one browser row unless the search box filters it out. Returns the row
## index, or -1 when the query hides the row (no thumbnail is fetched for it).
func _add_row(text: String, meta: Dictionary, preview_url := "") -> int:
	if not Util.search_matches(text, search_edit.text):
		_rows_hidden += 1
		return -1
	var idx := asset_list.add_item(text)
	asset_list.set_item_metadata(idx, meta)
	if not preview_url.is_empty():
		_thumbnails_pending += 1
		_fetch_thumbnail(_list_generation, idx, preview_url)
	return idx


## While a search is active the status line reports how many of the level's
## rows match; once the query is cleared, a search status gives way to a
## plain count (other status texts are left alone).
func _search_status() -> void:
	var q := search_edit.text.strip_edges()
	if q.is_empty():
		if _status_is_search:
			if _nav_level == NavLevel.ANIMATIONS and asset_list.item_count > 0:
				_set_status("Select an animation to pull (%d available)." % asset_list.item_count)
			else:
				_set_status("Showing all %d rows." % asset_list.item_count)
		return
	if asset_list.item_count == 0:
		_set_status("No matches for \"%s\"." % q)
	else:
		_set_status("%d of %d match \"%s\"" %
				[asset_list.item_count, asset_list.item_count + _rows_hidden, q])
	_status_is_search = true


## Rows whose state label arrived late from a detail fetch were rendered
## under their fallback label; re-render once so the list stays sorted.
func _resort_after_labels(gen: int, pending: Array) -> void:
	if await _complete_state_names(gen, pending) and gen == _list_generation:
		_render_current_level()


func _format_state_row(item: Dictionary) -> String:
	var label: String = Util.state_row_label(item)
	if label.is_empty():
		label = "(unnamed)"
	var raw_size: Variant = item.get("size")
	var size_info: Dictionary = raw_size if raw_size is Dictionary else {}
	var dims := "%dx%d" % [int(size_info.get("width", 0)), int(size_info.get("height", 0))] \
			if not size_info.is_empty() else ""
	var suffix := ""
	if not dims.is_empty():
		if item.has("animation_count"):
			suffix = "  [%s, %d anim]" % [dims, int(item.get("animation_count", 0))]
		else:
			suffix = "  [%s, %d dir]" % [dims, int(item.get("directions", 1))]
	return label + suffix


func _relabel_row(idx: int, item: Dictionary) -> void:
	if idx >= asset_list.item_count:
		return
	asset_list.set_item_text(idx, _format_state_row(item))


## Resolves the state label of rows whose list summary carried none, one
## detail fetch each. Returns true when at least one row was relabeled.
func _complete_state_names(gen: int, pending: Array) -> bool:
	var relabeled := false
	for pair in pending:
		if gen != _list_generation:
			return relabeled
		var idx: int = pair[0]
		var item: Dictionary = pair[1]
		var asset_id := str(item.get("id", ""))
		var cache_key := "%s:%s" % [_current_category, asset_id]
		var detail_json: Dictionary = {}
		if _detail_cache.has(cache_key):
			detail_json = _detail_cache[cache_key]
		else:
			var d: Dictionary
			if _current_category == "characters":
				d = await api.get_character_detail(self, asset_id)
			else:
				d = await api.get_object_detail(self, asset_id)
			if not (d.ok and d.json is Dictionary):
				continue
			detail_json = d.json
			_detail_cache[cache_key] = detail_json
		if gen != _list_generation:
			return relabeled
		var detail_state: Variant = detail_json.get("state_name")
		if detail_state != null and not str(detail_state).is_empty():
			item["state_name"] = str(detail_state)
			_state_name_cache[asset_id] = str(detail_state)
			_relabel_row(idx, item)
			relabeled = true
	return relabeled


## Sets the search box programmatically: the text_changed this raises must
## not count as the user typing (no re-filter, nothing remembered).
func _set_search_text(text: String) -> void:
	_syncing_query = true
	search_edit.text = text
	_syncing_query = false


## Drill-in: the level being entered starts unfiltered. The query typed on
## the level being left is already remembered by _on_search_edited, so Back
## can restore it.
func _enter_level_clearing_search(level: NavLevel) -> void:
	_query_by_level[level] = ""
	_set_search_text("")


## Back: bring back the query that was typed on the level being returned to.
func _restore_search_for(level: NavLevel) -> void:
	_set_search_text(str(_query_by_level.get(level, "")))


func _on_search_edited(text: String) -> void:
	if _syncing_query:
		return
	_query_by_level[_nav_level] = text
	if _nav_level == NavLevel.ANIMATIONS:
		_fill_animation_rows()
	else:
		_render_current_level()


## Android's IME (seen on a One UI 8 / Android 16 tablet) drops showSoftInput
## requests while its insets leash is mid-animation: the box takes focus, Godot
## asks for the keyboard, and nothing is drawn until the IME is reset. Every
## path that makes a text box ask for the keyboard restarts a watch on the
## keyboard height that asks again; the newest watch cancels the previous one.
func _on_text_edit_focus_entered(edit: LineEdit) -> void:
	_assure_keyboard(edit)


func _on_text_edit_editing_toggled(editing: bool, edit: LineEdit) -> void:
	if editing:
		_assure_keyboard(edit)


func _on_text_edit_gui_input(event: InputEvent, edit: LineEdit) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT and not mb.pressed:
			_assure_keyboard(edit)
	elif event is InputEventScreenTouch:
		if not (event as InputEventScreenTouch).pressed:
			_assure_keyboard(edit)


## `probe` (tests only) replaces the keyboard-height read: headless has no IME.
func _assure_keyboard(edit: LineEdit, probe: Callable = Callable()) -> void:
	if not probe.is_valid() and not _keyboard_watch_supported():
		return
	_kb_watch_id += 1
	var id := _kb_watch_id
	for i in range(KB_PROBES):
		await get_tree().create_timer(KB_PROBE_DELAY).timeout
		if not _keyboard_watch_alive(id, edit):
			return
		if _keyboard_height(probe) > 0:
			return
		if i < KB_PROBES - 1:
			_request_keyboard(edit)
	# Every request dropped: push the IME through a hide so the next show gets a
	# fresh animation leash, then ask once more before giving up.
	_keyboard_resets += 1
	if _keyboard_watch_supported():
		DisplayServer.virtual_keyboard_hide()
	await get_tree().create_timer(KB_RESET_DELAY).timeout
	if not _keyboard_watch_alive(id, edit):
		return
	_request_keyboard(edit)
	await get_tree().create_timer(KB_PROBE_DELAY).timeout
	if _keyboard_watch_alive(id, edit) and _keyboard_height(probe) <= 0:
		_set_status("Keyboard did not open: tap the keyboard icon in the bottom bar, "
				+ "pick your keyboard again, then tap the text box.", true)


## Only Android reports a keyboard height that tracks the IME actually drawn.
func _keyboard_watch_supported() -> bool:
	return OS.has_feature("android")


func _keyboard_watch_alive(id: int, edit: LineEdit) -> bool:
	return id == _kb_watch_id and is_instance_valid(edit) \
			and edit.has_focus() and edit.is_editable()


func _keyboard_height(probe: Callable) -> int:
	if probe.is_valid():
		return int(probe.call())
	return DisplayServer.virtual_keyboard_get_height()


## The request the LineEdit itself makes on a tap (its show_virtual_keyboard is
## not exposed to scripts).
func _request_keyboard(edit: LineEdit) -> void:
	_keyboard_requests += 1
	if not _keyboard_watch_supported():
		return
	var start := edit.caret_column
	var end := -1
	if edit.has_selection():
		start = edit.get_selection_from_column()
		end = edit.get_selection_to_column()
	# LineEdit's VirtualKeyboardType mirrors DisplayServer's value for value.
	var kb_type := edit.virtual_keyboard_type as DisplayServer.VirtualKeyboardType
	DisplayServer.virtual_keyboard_show(edit.text, edit.get_global_rect(),
			kb_type, edit.max_length, start, end)


func _open_state_animations(state_item: Dictionary) -> void:
	var asset_id := str(state_item.get("id", ""))
	var cache_key := "%s:%s" % [_current_category, asset_id]
	var detail: Dictionary = {}
	if _detail_cache.has(cache_key):
		detail = _detail_cache[cache_key]
	else:
		_set_busy(true)
		_set_status("Loading animations...")
		var d: Dictionary
		if _current_category == "characters":
			d = await api.get_character_detail(self, asset_id)
		else:
			d = await api.get_object_detail(self, asset_id)
		_set_busy(false)
		if not (d.ok and d.json is Dictionary):
			_set_status("Failed to load asset details: %s" % str(d.get("error", "unknown error")), true)
			return
		detail = d.json
		_detail_cache[cache_key] = detail
	var detail_state: Variant = detail.get("state_name")
	if detail_state != null and not str(detail_state).is_empty():
		state_item["state_name"] = str(detail_state)
		_state_name_cache[asset_id] = str(detail_state)
	_nav_level = NavLevel.ANIMATIONS
	_enter_level_clearing_search(NavLevel.ANIMATIONS)
	_update_nav_controls()
	var kind := "character" if _current_category == "characters" else "object"
	var raw_aname: Variant = state_item.get("name", detail.get("name", "Asset"))
	_state_asset_id = asset_id
	_state_asset_name = "Asset" if raw_aname == null or str(raw_aname).is_empty() else str(raw_aname)
	var raw_sname: Variant = state_item.get("state_name", detail.get("state_name"))
	_state_state_name = "" if raw_sname == null else str(raw_sname)
	_state_leaves = Util.sort_animation_leaves(
			Util.extract_animation_leaves(detail, asset_id, kind))
	_fill_animation_rows()
	if search_edit.text.strip_edges().is_empty():
		if _state_leaves.is_empty():
			_set_status("No animations or rotations found for this state.")
		else:
			_set_status("Select an animation to pull (%d available)." % _state_leaves.size())


## (Re)fills the list with the open state's animation rows: sorted, and
## reduced to the rows the search box matches.
func _fill_animation_rows() -> void:
	_list_generation += 1
	_reset_touch_scroll(true)
	_last_tap_index = -1
	asset_list.clear()
	_rows_hidden = 0
	for leaf in _state_leaves:
		var leaf_meta: Dictionary = leaf.duplicate()
		leaf_meta["category"] = _current_category
		leaf_meta["asset_id"] = _state_asset_id
		leaf_meta["asset_name"] = _state_asset_name
		leaf_meta["state_name"] = _state_state_name
		_add_row(_format_leaf_row(leaf_meta), leaf_meta, str(leaf_meta.get("preview_url", "")))
	_update_action_buttons()
	_search_status()


## Row text of an animation or rotations leaf.
func _format_leaf_row(leaf: Dictionary) -> String:
	if leaf["kind"] == "rotations":
		var sz: Dictionary = leaf.get("size", {}) if leaf.get("size") is Dictionary else {}
		var dims := "%dx%d" % [int(sz.get("width", 0)), int(sz.get("height", 0))] \
				if not sz.is_empty() and int(sz.get("width", 0)) > 0 else ""
		if leaf["label"] == "Base image":
			return "Base image  [%s]" % dims if not dims.is_empty() else "Base image"
		return "Rotations  [%s, %d dir]" % [dims, int(leaf["frame_count"])] \
				if not dims.is_empty() else "Rotations  [%d dir]" % int(leaf["frame_count"])
	if str(leaf["direction"]).is_empty():
		return "%s  [%df]" % [leaf["label"], int(leaf["frame_count"])]
	return "%s — %s  [%df]" % [leaf["label"], leaf["direction"], int(leaf["frame_count"])]


func _on_back_pressed() -> void:
	if _busy:
		return
	if _nav_level == NavLevel.FOLDERS \
			or (_nav_level == NavLevel.CATEGORIES and not _has_folders):
		return
	match _nav_level:
		NavLevel.ANIMATIONS:
			_nav_level = NavLevel.ASSETS if _skipped_states_level else NavLevel.STATES
		NavLevel.STATES:
			_nav_level = NavLevel.ASSETS
		NavLevel.ASSETS:
			_nav_level = NavLevel.CATEGORIES
		NavLevel.CATEGORIES:
			_nav_level = NavLevel.FOLDERS
	_restore_search_for(_nav_level)
	_render_current_level()


func _on_asset_item_selected(index: int) -> void:
	if _busy:
		return
	var meta: Variant = asset_list.get_item_metadata(index)
	if not (meta is Dictionary):
		return
	match str(meta.get("kind", "")):
		"folder":
			_enter_level_clearing_search(NavLevel.CATEGORIES)
			_current_folder = str(meta.get("key", "__all__"))
			_current_folder_label = str(meta.get("label", ""))
			_nav_level = NavLevel.CATEGORIES
			_render_current_level()
		"category":
			_enter_level_clearing_search(NavLevel.ASSETS)
			_current_category = str(meta.get("category", "characters"))
			_nav_level = NavLevel.ASSETS
			_render_current_level()
		"asset_group":
			var grp: Dictionary = meta.get("group", {})
			_current_asset_group = grp
			var states: Array = grp.get("states", [])
			if states.size() == 1:
				_skipped_states_level = true
				_current_state = states[0]
				await _open_state_animations(_current_state)
			else:
				_skipped_states_level = false
				_enter_level_clearing_search(NavLevel.STATES)
				_nav_level = NavLevel.STATES
				_render_current_level()
		"state":
			_skipped_states_level = false
			_current_state = meta.get("item", {})
			await _open_state_animations(_current_state)
		"animation", "rotations":
			_update_action_buttons()
			var urls: Variant = meta.get("frame_urls", [])
			if urls is Array and urls.is_empty():
				_set_status("No frame PNG URLs available for this item.", true)
			else:
				_set_status("Ready to pull: %s (%d frame(s))." %
						[asset_list.get_item_text(index), int(meta.get("frame_count", 0))])


func _process(delta: float) -> void:
	if not _scroll_decelerating:
		set_process(false)
		return
	var vbar := asset_list.get_v_scroll_bar()
	if vbar == null or vbar.max_value <= vbar.page:
		_scroll_decelerating = false
		_scroll_velocity = 0.0
		set_process(false)
		return
	var max_scroll := maxf(vbar.min_value, vbar.max_value - vbar.page)
	var prev := vbar.value
	vbar.value = clampf(vbar.value + _scroll_velocity * delta, vbar.min_value, max_scroll)
	_scroll_velocity = lerpf(_scroll_velocity, 0.0, minf(1.0, delta * SCROLL_DECEL))
	if absf(_scroll_velocity) < SCROLL_MIN_VELOCITY or is_equal_approx(vbar.value, prev):
		_scroll_decelerating = false
		_scroll_velocity = 0.0
		set_process(false)


func _on_asset_list_gui_input(event: InputEvent) -> void:
	if event is InputEventScreenTouch or event is InputEventScreenDrag:
		return
	if event is InputEventPanGesture:
		var pan := event as InputEventPanGesture
		var vbar := asset_list.get_v_scroll_bar()
		if vbar != null and vbar.max_value > vbar.page:
			var max_scroll := maxf(vbar.min_value, vbar.max_value - vbar.page)
			vbar.value = clampf(vbar.value + pan.delta.y * 24.0, vbar.min_value, max_scroll)
		asset_list.accept_event()
		return
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index != MOUSE_BUTTON_LEFT:
			return
		if mb.pressed:
			_scroll_decelerating = false
			_scroll_velocity = 0.0
			set_process(false)
			_touch_pressed = true
			_touch_dragging = false
			_touch_start_pos = mb.position
			_touch_last_y = mb.position.y
			_touch_last_msec = Time.get_ticks_msec()
			_touch_press_index = asset_list.get_item_at_position(mb.position, true)
			asset_list.accept_event()
		else:
			if not _touch_pressed:
				return
			var was_dragging := _touch_dragging
			var press_idx := _touch_press_index
			var release_idx := asset_list.get_item_at_position(mb.position, true)
			_touch_pressed = false
			_touch_dragging = false
			_touch_press_index = -1
			asset_list.accept_event()
			if was_dragging:
				if absf(_scroll_velocity) >= SCROLL_MIN_VELOCITY:
					_scroll_decelerating = true
					set_process(true)
				return
			var tap_idx := release_idx if release_idx >= 0 else press_idx
			if tap_idx >= 0 and tap_idx < asset_list.item_count and not asset_list.is_item_disabled(tap_idx):
				asset_list.select(tap_idx)
				var now := Time.get_ticks_msec()
				if _nav_level == NavLevel.ANIMATIONS and tap_idx == _last_tap_index and (now - _last_tap_msec) <= DOUBLE_TAP_MS:
					_last_tap_index = -1
					await _on_pull_animation_pressed()
				else:
					_last_tap_index = tap_idx
					_last_tap_msec = now
					await _on_asset_item_selected(tap_idx)
		return
	if event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		if not _touch_pressed:
			return
		if not _touch_dragging and mm.position.distance_to(_touch_start_pos) >= SCROLL_DEADZONE:
			_touch_dragging = true
		if _touch_dragging:
			var now := Time.get_ticks_msec()
			var dy := mm.position.y - _touch_last_y
			var dt := maxf((now - _touch_last_msec) / 1000.0, 0.008)
			var vbar := asset_list.get_v_scroll_bar()
			if vbar != null and vbar.max_value > vbar.page:
				var max_scroll := maxf(vbar.min_value, vbar.max_value - vbar.page)
				vbar.value = clampf(vbar.value - dy, vbar.min_value, max_scroll)
			_scroll_velocity = -dy / dt
			_touch_last_y = mm.position.y
			_touch_last_msec = now
			asset_list.accept_event()


func _on_asset_item_activated(index: int) -> void:
	if _busy:
		return
	var meta: Variant = asset_list.get_item_metadata(index)
	if _nav_level == NavLevel.ANIMATIONS and meta is Dictionary \
			and str(meta.get("kind", "")) in ["animation", "rotations"]:
		await _on_pull_animation_pressed()
	else:
		await _on_asset_item_selected(index)


func _fetch_thumbnail(gen: int, idx: int, url: String) -> void:
	# Session memory cache first: re-filtering a long list must not re-decode.
	var cache_key := url.md5_text()
	var texture: Texture2D = null
	if _thumb_cache.has(cache_key):
		texture = _thumb_cache[cache_key]
	else:
		texture = await _load_thumbnail(url)
		if texture != null:
			_thumb_cache[cache_key] = texture
	_thumbnails_pending = maxi(0, _thumbnails_pending - 1)
	if texture == null or gen != _list_generation:
		return  # the list was refreshed meanwhile; discard stale result
	if idx >= asset_list.item_count:
		return
	asset_list.set_item_icon(idx, texture)


## Decodes a preview PNG — disk cache first (the same preview is never
## refetched between sessions), then the auth-free CDN — into a THUMB_SIZE
## texture. Null when nothing could be loaded.
func _load_thumbnail(url: String) -> Texture2D:
	var cache_path := "user://pixellab_cache/%s.png" % url.md5_text()
	var bytes := PackedByteArray()
	if FileAccess.file_exists(cache_path):
		var cached := FileAccess.open(cache_path, FileAccess.READ)
		if cached != null:
			bytes = cached.get_buffer(cached.get_length())
	if bytes.is_empty():
		bytes = await api.fetch_preview(self, url)
		if not bytes.is_empty():
			DirAccess.make_dir_recursive_absolute(cache_path.get_base_dir())
			var cache_file := FileAccess.open(cache_path, FileAccess.WRITE)
			if cache_file != null:
				cache_file.store_buffer(bytes)
				cache_file.close()
	if bytes.is_empty():
		return null
	var image := Image.new()
	if image.load_png_from_buffer(bytes) != OK:
		return null
	image.resize(THUMB_SIZE, THUMB_SIZE, Image.INTERPOLATE_NEAREST)
	return ImageTexture.create_from_image(image)


func _selected_asset() -> Dictionary:
	var selected := asset_list.get_selected_items()
	if selected.is_empty():
		return {}
	var meta: Variant = asset_list.get_item_metadata(selected[0])
	return meta if meta is Dictionary else {}


## Downloads PNG frame URLs for the selected animation/rotations leaf via
## auth-free CDN fetch and decodes them into Images.
func _download_leaf_images(leaf: Dictionary) -> Dictionary:
	var urls: Variant = leaf.get("frame_urls", [])
	if not (urls is Array) or urls.is_empty():
		return {"ok": false, "images": [], "error": "No frame PNG URLs available."}
	var images: Array = []
	for i in range(urls.size()):
		_set_status("Downloading frame %d/%d..." % [i + 1, urls.size()])
		var bytes = await api.fetch_preview(self, str(urls[i]))
		if bytes.is_empty():
			return {"ok": false, "images": [],
					"error": "Failed to download frame %d/%d." % [i + 1, urls.size()]}
		var img := Image.new()
		if img.load_png_from_buffer(bytes) != OK:
			return {"ok": false, "images": [],
					"error": "Frame %d/%d is not a valid PNG." % [i + 1, urls.size()]}
		images.append(img)
	return {"ok": true, "images": images, "error": ""}


## Pull Animation: downloads native-dimension PNG frames and creates a single
## tagged Pixelorama project sized strictly to that animation's dimensions.
func _on_pull_animation_pressed() -> void:
	if _busy:
		return
	var leaf := _selected_asset()
	var kind := str(leaf.get("kind", ""))
	if kind != "animation" and kind != "rotations":
		_set_status("Select an animation or rotations entry first.", true)
		return
	var urls: Variant = leaf.get("frame_urls", [])
	if not (urls is Array) or urls.is_empty():
		_set_status("No frame PNG URLs available for this item.", true)
		return
	_set_busy(true)
	var dl := await _download_leaf_images(leaf)
	if not dl.ok:
		_set_busy(false)
		_set_status(dl.error, true)
		return
	var images: Array = dl.images
	var w := 0
	var h := 0
	for img: Image in images:
		w = maxi(w, img.get_width())
		h = maxi(h, img.get_height())
	if w <= 0 or h <= 0:
		_set_busy(false)
		_set_status("Downloaded frames have invalid dimensions.", true)
		return
	var ProjectClass: GDScript = load("res://src/Classes/Project.gd")
	var PixelLayerClass: GDScript = load("res://src/Classes/Layers/PixelLayer.gd")
	var FrameClass: GDScript = load("res://src/Classes/Frame.gd")
	var AnimationTagClass: GDScript = load("res://src/Classes/AnimationTag.gd")
	var dir_str := str(leaf.get("direction", ""))
	var title := "%s - %s" % [leaf.get("asset_name", "Asset"), leaf.get("label", "Animation")]
	if not dir_str.is_empty():
		title += " (%s)" % dir_str
	var empty_frames := Array([], TYPE_OBJECT, &"RefCounted", FrameClass)
	var project: Variant = ProjectClass.new(empty_frames, title, Vector2i(w, h))
	project.fps = 4.0 if kind == "rotations" else 8.0
	var layer: Variant = PixelLayerClass.new(project, str(leaf.get("label", "Layer")))
	layer.index = 0
	project.layers.append(layer)
	for img: Image in images:
		var frame_img: Image = img.duplicate()
		if frame_img.get_format() != project.get_image_format():
			frame_img.convert(project.get_image_format())
		if frame_img.get_size() != Vector2i(w, h):
			var padded := Image.create_empty(w, h, false, project.get_image_format())
			@warning_ignore("integer_division")
			var ox := (w - frame_img.get_width()) / 2
			@warning_ignore("integer_division")
			var oy := (h - frame_img.get_height()) / 2
			padded.blit_rect(frame_img,
					Rect2i(0, 0, frame_img.get_width(), frame_img.get_height()),
					Vector2i(ox, oy))
			frame_img = padded
		var frame: Variant = FrameClass.new()
		frame.cels.append(layer.new_cel_from_image(frame_img))
		project.frames.append(frame)
	project.order_layers()
	var tag_name := str(leaf.get("tag_name", "anim"))
	var tags: Array = project.animation_tags.duplicate()
	tags.clear()
	tags.append(AnimationTagClass.new(tag_name, Color.RED, 1, images.size()))
	project.animation_tags = tags
	Global.projects.append(project)
	if Global.tabs != null:
		Global.tabs.current_tab = Global.tabs.get_tab_count() - 1
	else:
		Global.current_project = project
	var source: Dictionary
	if kind == "rotations":
		source = {
			"source": str(leaf.get("category", "characters")),
			"id": str(leaf.get("asset_id", "")),
			"name": str(leaf.get("asset_name", "Asset")),
			"state_name": str(leaf.get("state_name", "")),
			"animation_label": str(leaf.get("label", "Rotations")),
			"pulled_mode": "direct_rotations",
			"map": {Util.ROTATIONS_TAG: str(leaf.get("target", ""))},
			"rotations_directions": leaf.get("directions", []),
			"canvas": {"width": w, "height": h},
			"pulled_at": Time.get_datetime_string_from_system(),
		}
	else:
		source = {
			"source": str(leaf.get("category", "characters")),
			"id": str(leaf.get("asset_id", "")),
			"name": str(leaf.get("asset_name", "Asset")),
			"state_name": str(leaf.get("state_name", "")),
			"animation_label": str(leaf.get("label", "Animation")),
			"direction": dir_str,
			"pulled_mode": "animation",
			"map": {tag_name: str(leaf.get("target", ""))},
			"canvas": {"width": w, "height": h},
			"pulled_at": Time.get_datetime_string_from_system(),
		}
	project.set_meta("pixellab_source", source)
	_set_busy(false)
	_refresh_save_tags()
	_set_status("Pulled %s (%dx%d, %d frames). Ready to edit and Save back." %
			[title, w, h, images.size()])


## Pull as Sheet Layer: downloads PNG frames, stitches into a horizontal strip,
## and adds it as a new layer in the current project.
func _on_pull_sheet_pressed() -> void:
	if _busy:
		return
	var leaf := _selected_asset()
	var kind := str(leaf.get("kind", ""))
	if kind != "animation" and kind != "rotations":
		_set_status("Select an animation or rotations entry first.", true)
		return
	if Global.current_project == null:
		_set_status("No project open.", true)
		return
	var urls: Variant = leaf.get("frame_urls", [])
	if not (urls is Array) or urls.is_empty():
		_set_status("No frame PNG URLs available for this item.", true)
		return
	_set_busy(true)
	var dl := await _download_leaf_images(leaf)
	if not dl.ok:
		_set_busy(false)
		_set_status(dl.error, true)
		return
	var images: Array = dl.images
	var strip: Image = Util.stitch_horizontal_strip(images)
	if strip == null:
		_set_busy(false)
		_set_status("Failed to stitch downloaded frames.", true)
		return
	var layer_name := str(leaf.get("label", "Layer"))
	var dir_str := str(leaf.get("direction", ""))
	if not dir_str.is_empty():
		layer_name += " (%s)" % dir_str
	OpenSave.open_image_as_new_layer(strip, layer_name)
	_set_busy(false)
	_set_status("Pulled %s as sheet layer (%dx%d, %d frames)." %
			[layer_name, strip.get_width(), strip.get_height(), images.size()])


## Builds the per-direction save jobs for the project's rotations tag.
## Direct-pulled rotations use their recorded direction order without fetching
## a spritesheet; legacy Aseprite-pulled projects fall back to fresh layout.
func _rotations_jobs_for(project: Variant, source: Dictionary, canvas := {}) -> Dictionary:
	var none := {"ok": false, "error": "", "jobs": []}
	var map: Dictionary = source.get("map", {})
	var marker := str(map.get(Util.ROTATIONS_TAG, ""))
	if not marker.begins_with("rotations:"):
		none["error"] = "this asset has no state rotations"
		return none
	var tag: Variant = null
	for t in project.animation_tags:
		if str(t.name) == Util.ROTATIONS_TAG:
			tag = t
			break
	if tag == null:
		none["error"] = "the project has no rotations tag"
		return none
	if str(source.get("pulled_mode", "")) == "direct_rotations":
		var dirs: Variant = source.get("rotations_directions", [])
		if dirs is Array and not dirs.is_empty():
			var stored_canvas: Variant = source.get("canvas", canvas)
			return Util.direct_rotations_plan(marker, int(tag.from), int(tag.to),
					dirs, stored_canvas if stored_canvas is Dictionary else canvas)
	var asset_id := str(source.get("id", ""))
	if canvas.is_empty():
		_set_status("Fetching asset canvas size...")
		var d: Dictionary
		if str(source.get("source", "characters")) == "characters":
			d = await api.get_character_detail(self, asset_id)
		else:
			d = await api.get_object_detail(self, asset_id)
		if d.ok and d.json is Dictionary:
			canvas = d.json.get("size", {})
	_set_status("Planning rotations save-back (fetching fresh layout)...")
	var sheet = await api.download_spritesheet(self,
			str(source.get("source", "characters")), asset_id)
	if not sheet.ok:
		none["error"] = "spritesheet fetch failed: %s" % sheet.error
		return none
	return Util.rotations_plan(marker, int(tag.from), int(tag.to), sheet.layout,
			source.get("rotations_directions", []), canvas)


## Renders and pushes one job set (the shared write path of Save back /
## Save all back). A failing job never blocks the others. Returns
## {saved, changed, failed, undo_entries}.
func _push_jobs(jobs: Array) -> Dictionary:
	var saved := 0
	var changed_total := 0
	var failed: Array = []
	var undo_entries: Array = []
	for job in jobs:
		var label: String = str(job["tag_name"])
		if job.has("direction"):
			label = "%s/%s" % [label, job["direction"]]
		var done := saved + failed.size()
		_set_status("Saving %s (%d/%d)..." % [label, done + 1, jobs.size()])
		var frames: Array = []
		var render_failed := false
		for i in range(int(job["from"]) - 1, int(job["to"])):
			var frame = Global.current_project.frames[i]
			var img: Image = Export.blended_frames.get(frame)
			if img == null:
				failed.append("%s: frame %d failed to render" % [label, i + 1])
				render_failed = true
				break
			var png := img.save_png_to_buffer()
			if png.is_empty():
				failed.append("%s: PNG encoding failed on frame %d" % [label, i + 1])
				render_failed = true
				break
			frames.append(png)
		if render_failed:
			continue
		var is_rotation_push: bool = job.has("direction") and frames.size() == 1
		var res: Dictionary
		if is_rotation_push:
			res = await api.save_to_asset(self, str(job["target"]), [],
					_crop_to_canvas(frames[0], job.get("canvas", {})))
		else:
			res = await api.save_to_asset(self, str(job["target"]), frames)
		if not res.ok:
			failed.append("%s: %s" % [label, res.error])
			continue
		saved += 1
		var body: Dictionary = res.json if res.json is Dictionary else {}
		changed_total += int(body.get("changed_pixels", 0))
		var previous: Array = Util.previous_frames_to_pngs(body)
		if not previous.is_empty():
			undo_entries.append({"target": str(job["target"]), "frames": previous,
					"mode": "image" if is_rotation_push else "frames"})
	return {"saved": saved, "changed": changed_total, "failed": failed,
			"undo_entries": undo_entries}


## Save back: sends the edited frames of the chosen tag to the exact cloud
## animation or rotations they were pulled from.
func _on_save_back_pressed() -> void:
	if _busy:
		return
	var project: Variant = Global.current_project
	if project == null:
		return
	if not project.has_meta("pixellab_source"):
		_set_status("This project was not pulled from PixelLab — pull an asset first.", true)
		return
	if save_tag_option.selected < 0:
		_set_status("Pick which tagged animation to save back.", true)
		return
	var source: Dictionary = project.get_meta("pixellab_source")
	var tag_name := save_tag_option.get_item_text(save_tag_option.selected)
	var map: Dictionary = source.get("map", {})
	var target: String = str(map.get(tag_name, ""))
	if target.is_empty():
		_set_status("Tag '%s' has no cloud target (was it added after the pull?)" % tag_name, true)
		return
	var tag: Variant = null
	for t in project.animation_tags:
		if t.name == tag_name:
			tag = t
			break
	if tag == null:
		_set_status("Tag '%s' vanished from the timeline." % tag_name, true)
		return
	_set_busy(true)
	var jobs: Array = []
	if target.begins_with("rotations:"):
		var plan: Dictionary = await _rotations_jobs_for(project, source)
		if not plan.ok:
			_set_busy(false)
			_set_status("Rotations cannot be saved back: %s" % plan.error, true)
			return
		jobs = plan.jobs
	else:
		jobs = [{"tag_name": tag_name, "target": target,
				"from": tag.from, "to": tag.to, "frame_count": tag.to - tag.from + 1}]
	Export.cache_blended_frames(project)
	var out: Dictionary = await _push_jobs(jobs)
	if not out.undo_entries.is_empty():
		project.set_meta("pixellab_undo", {"entries": out.undo_entries})
	_set_busy(false)
	_refresh_save_tags()
	if out.failed.is_empty():
		_set_status("Saved %d/%d push(es) back to %s — cloud pixels changed: %d%s" %
				[out.saved, jobs.size(), source.get("name", "asset"), out.changed,
				". Undo is available." if not out.undo_entries.is_empty() else ""])
	else:
		_set_status("Saved %d/%d back to %s. FAILED: %s" %
				[out.saved, jobs.size(), source.get("name", "asset"), "; ".join(out.failed)], true)


## Save all back: pushes every mapped tag in the project (used for multi-tag
## Aseprite projects or single-tag projects alike).
func _on_save_all_pressed() -> void:
	if _busy:
		return
	var project: Variant = Global.current_project
	if project == null:
		return
	if not project.has_meta("pixellab_source"):
		_set_status("This project was not pulled from PixelLab — pull an asset first.", true)
		return
	var source: Dictionary = project.get_meta("pixellab_source")
	var map: Dictionary = source.get("map", {})
	var jobs: Array = Util.collect_save_jobs(project.animation_tags, map)
	var want_rotations := Util.has_mapped_rotations(project.animation_tags, map)
	if jobs.is_empty() and not want_rotations:
		_set_status("No tagged animation has a cloud target — pull the asset again to rebuild the mapping.", true)
		return
	_set_busy(true)
	var asset_id := str(source.get("id", ""))
	var category := str(source.get("source", "characters"))
	var has_animations := not Util.collect_save_jobs(project.animation_tags, map).is_empty()
	var detail: Dictionary = {"ok": false}
	if has_animations or want_rotations:
		_set_status("Checking against PixelLab...")
		if category == "characters":
			detail = await api.get_character_detail(self, asset_id)
		else:
			detail = await api.get_object_detail(self, asset_id)
	var rotations_error := ""
	if want_rotations:
		var canvas: Dictionary = detail.json.get("size", {}) \
				if detail.ok and detail.json is Dictionary else {}
		var plan: Dictionary = await _rotations_jobs_for(project, source, canvas)
		if plan.ok:
			jobs.append_array(plan.jobs)
		else:
			rotations_error = plan.error
	if has_animations and detail.ok and detail.json is Dictionary:
		var mismatches: Array = Util.count_mismatches(jobs, detail.json)
		if not mismatches.is_empty():
			var parts := []
			for m in mismatches:
				parts.append("%s: cloud has %d frames, project has %d" %
						[m["tag_name"], m["expected"], m["actual"]])
			_set_busy(false)
			_set_status("Nothing was pushed — frame counts changed since the pull: %s. Match the counts and try again (pad or crop with transparent frames, never rescale)." %
					"; ".join(parts), true)
			return
	_set_status("Rendering frames...")
	Export.cache_blended_frames(project)
	var out: Dictionary = await _push_jobs(jobs)
	if not rotations_error.is_empty():
		out["failed"].append("rotations: %s" % rotations_error)
	if not out.undo_entries.is_empty():
		project.set_meta("pixellab_undo", {"entries": out.undo_entries})
	_set_busy(false)
	_refresh_save_tags()
	var summary := ("Saved %d/%d push(es) back to %s — cloud pixels changed: %d"
			% [out.saved, jobs.size(), source.get("name", "asset"), out.changed])
	if out.failed.is_empty():
		_set_status(summary + (". Undo is available." if not out.undo_entries.is_empty() else ""))
	else:
		_set_status(summary + ". FAILED: " + "; ".join(out.failed), true)


## Undo the last save-back: pushes previous_frames back to restore the cloud
## asset byte-for-byte.
func _on_undo_pressed() -> void:
	if _busy:
		return
	var project: Variant = Global.current_project
	if project == null or not project.has_meta("pixellab_undo"):
		_set_status("Nothing to undo — no save-back has happened in this session.", true)
		return
	var entries: Array = project.get_meta("pixellab_undo").get("entries", [])
	_set_busy(true)
	var restored := 0
	var failed: Array = []
	for entry in entries:
		_set_status("Restoring %s (%d/%d)..." %
				[str(entry["target"]), restored + failed.size() + 1, entries.size()])
		var mode := str(entry.get("mode", "frames"))
		var res: Dictionary
		if mode == "image" and not entry["frames"].is_empty():
			res = await api.save_to_asset(self, str(entry["target"]), [],
					entry["frames"][0])
		else:
			res = await api.save_to_asset(self, str(entry["target"]), entry["frames"])
		if res.ok:
			restored += 1
		else:
			failed.append("%s: %s" % [entry["target"], res.error])
	_set_busy(false)
	if failed.is_empty():
		project.remove_meta("pixellab_undo")
		_refresh_save_tags()
		_set_status("Undone — %d target(s) restored to their previous pixels." % restored)
	else:
		_set_status("Undo partly failed (%d/%d restored — snapshot kept, try again): %s" %
				[restored, entries.size(), "; ".join(failed)], true)


## Publish the selected tag (or the whole project if no tag applies) to the
## PixelLab gallery as an animated GIF.
func _on_publish_gif_pressed() -> void:
	if _busy:
		return
	var project: Variant = Global.current_project
	if project == null or project.is_empty():
		_set_status("No project open.", true)
		return
	_set_busy(true)
	_set_status("Rendering frames for GIF...")
	Export.cache_blended_frames(project)
	var images: Array = []
	var tag_name := "all frames"
	if save_tag_option.selected >= 0:
		var chosen := save_tag_option.get_item_text(save_tag_option.selected)
		for t in project.animation_tags:
			if t.name == chosen:
				for i in range(t.from - 1, t.to):
					images.append(Export.blended_frames.get(project.frames[i]))
				tag_name = t.name
				break
	if images.is_empty():
		for frame in project.frames:
			images.append(Export.blended_frames.get(frame))
	for img in images:
		if img == null:
			_set_busy(false)
			_set_status("Frame rendering failed.", true)
			return
	var exporter := GIFExporter.new(images[0].get_width(), images[0].get_height())
	for img in images:
		var rgba: Image = img.duplicate()
		if rgba.get_format() != Image.FORMAT_RGBA8:
			rgba.convert(Image.FORMAT_RGBA8)
		exporter.add_frame(rgba, 1.0 / maxf(project.fps, 1.0), MedianCutQuantization)
	var gif := exporter.export_file_data()
	var pub_name := "%s (%s)" % [project.name, tag_name]
	if pub_name.length() > 120:
		pub_name = pub_name.substr(0, 120)
	_set_status("Publishing to your PixelLab gallery...")
	var res = await api.save_to_asset(self, "gallery:new", [], gif, "gif", pub_name)
	_set_busy(false)
	if not res.ok:
		_set_status("Publish failed: %s" % res.error, true)
		return
	var body: Dictionary = res.json if res.json is Dictionary else {}
	_set_status("Published to your gallery as %s — view it on pixellab.ai (Creator gallery)." %
			str(body.get("target", "?")))


func _on_upload_pressed() -> void:
	if _busy:
		return
	var project: Variant = Global.current_project
	if project == null or project.is_empty():
		_set_status("No project open.", true)
		return
	_set_busy(true)
	_set_status("Flattening current frame...")
	Export.cache_blended_frames(project)
	var frame = project.frames[project.current_frame]
	var image: Image = Export.blended_frames.get(frame)
	if image == null:
		_set_busy(false)
		_set_status("Flattening failed.", true)
		return
	if image.get_width() > MAX_UPLOAD_SIZE or image.get_height() > MAX_UPLOAD_SIZE:
		_set_busy(false)
		_set_status("Frame is %dx%d — PixelLab accepts objects up to %dx%d. Scale it down first." %
				[image.get_width(), image.get_height(), MAX_UPLOAD_SIZE, MAX_UPLOAD_SIZE], true)
		return
	var png := image.save_png_to_buffer()
	if png.is_empty():
		_set_busy(false)
		_set_status("PNG encoding failed.", true)
		return
	_set_status("Uploading to your PixelLab library...")
	var res = await api.import_object(self, png, project.name)
	_set_busy(false)
	if not res.ok:
		_set_status("Upload failed: %s" % res.error, true)
		return
	var object_id: String = str(res.json.get("object_id", "?")) if res.json is Dictionary else "?"
	_set_status("Uploaded! Object id: %s (check your library on pixellab.ai)." % object_id)


## Centre-crops a PNG to the given {width, height} canvas when they differ.
func _crop_to_canvas(png: PackedByteArray, canvas: Dictionary) -> PackedByteArray:
	if canvas.is_empty() or not (canvas.has("width") and canvas.has("height")):
		return png
	var img := Image.new()
	if img.load_png_from_buffer(png) != OK:
		return png
	var cw := int(canvas["width"])
	var ch := int(canvas["height"])
	if cw <= 0 or ch <= 0 or (img.get_width() == cw and img.get_height() == ch):
		return png
	if img.get_width() < cw or img.get_height() < ch:
		return png
	@warning_ignore("integer_division")
	var x := (img.get_width() - cw) / 2
	@warning_ignore("integer_division")
	var y := (img.get_height() - ch) / 2
	return img.get_region(Rect2i(x, y, cw, ch)).save_png_to_buffer()

## Called by Pixelorama when the user clicks the Project-menu entry this
## extension registered (menu metadata convention — see ExtensionsApi).
func menu_item_clicked() -> void:
	popup()

@tool
extends EditorExportPlatformExtension

## A fake "ShipThis (Android)" or "ShipThis (iOS)" export platform.
## The "Mode" option picks how _export_project waits for the fake cloud build:
## - Background: start the build, return at once, the file arrives later.
## - Await: `await` the build inside _export_project (does Godot wait for this?).
## - Block: loop with OS.delay_msec until the build ends (the editor freezes).
## - Network: synchronously upload a test ZIP and wait for the server's response.

enum Mode { BACKGROUND, AWAIT, BLOCK, NETWORK }

const UPLOAD_HOST := "127.0.0.1"
const UPLOAD_PORT := 8080
const UPLOAD_PATH := "/upload"
const UPLOAD_TIMEOUT_MSEC := 30_000
const TEST_ZIP := "res://addons/shipthis-v2/test-20mb.zip"
const BOUNDARY := "----ShipThisUploadBoundary"

var target := "Android"
var plugin  # the EditorPlugin in plugin.gd (untyped: it calls start_job)

var _logo: Texture2D


func _get_name() -> String:
	return "ShipThis (%s)" % target


func _get_os_name() -> String:
	return target


func _get_logo() -> Texture2D:
	if _logo == null:
		var size := floori(32 * EditorInterface.get_editor_scale())
		var image := (load("res://addons/shipthis-v2/logo.png") as Texture2D).get_image()
		image.resize(size, size, Image.INTERPOLATE_LANCZOS)
		_logo = ImageTexture.create_from_image(image)
	return _logo


func _get_run_icon() -> Texture2D:
	return _get_logo()


func _get_platform_features() -> PackedStringArray:
	return PackedStringArray(["mobile", target.to_lower()])


func _get_preset_features(_preset: EditorExportPreset) -> PackedStringArray:
	return PackedStringArray(["etc2", "astc"])


func _get_binary_extensions(_preset: EditorExportPreset) -> PackedStringArray:
	return PackedStringArray(["aab", "apk"]) if target == "Android" else PackedStringArray(["ipa"])


func _get_export_options() -> Array:
	var options := [
		{
			"name": "mock/mode",
			"type": TYPE_INT,
			"hint": PROPERTY_HINT_ENUM,
			"hint_string": "Background,Await,Block,Network",
			"default_value": Mode.BACKGROUND,
		},
		{
			"name": "mock/build_seconds",
			"type": TYPE_INT,
			"hint": PROPERTY_HINT_RANGE,
			"hint_string": "5,300,1",
			"default_value": 30,
		},
		{
			"name": "mock/signed_in",
			"type": TYPE_BOOL,
			"default_value": true,
		},
	]
	if target == "iOS":
		options.append({
			"name": "mock/ios_setup_done",
			"type": TYPE_BOOL,
			"default_value": false,
		})
	return options


func _has_valid_export_configuration(preset: EditorExportPreset, _debug: bool) -> bool:
	var errors := PackedStringArray()
	if not preset.get_or_env("mock/signed_in", ""):
		errors.append("Not signed in. Use Project → Tools → ShipThis → Sign in.")
	if target == "iOS" and not preset.get_or_env("mock/ios_setup_done", ""):
		errors.append("iOS is not set up yet. Finish setup: https://shipth.is/games/<id>/setup/ios")
	set_config_error("\n".join(errors))
	return errors.is_empty()


func _has_valid_project_configuration(_preset: EditorExportPreset) -> bool:
	return true


func _export_project(preset: EditorExportPreset, _debug: bool, path: String, _flags: int) -> Error:
	var mode: int = preset.get_or_env("mock/mode", "")
	var seconds: float = preset.get_or_env("mock/build_seconds", "")
	match mode:
		Mode.BACKGROUND:
			plugin.start_job(target, path, seconds)
			add_message(EXPORT_MESSAGE_INFO, "ShipThis", "Build started in the cloud. Follow it in the export dialog. The file will be saved to " + path)
			return OK
		Mode.AWAIT:
			var job: Node = plugin.start_job(target, path, seconds)
			await job.finished
			add_message(EXPORT_MESSAGE_INFO, "ShipThis", "Build finished: " + path)
			return OK
		Mode.NETWORK:
			return _upload_test_zip()
		_:
			return _export_blocking(path, seconds)


## Blocking multipart upload to the local test server.
## HTTPRequest needs idle frames to deliver request_completed, so it cannot be
## awaited from _export_project. Drive HTTPClient directly instead and poll it
## until the response is in; the editor freezes until the upload finishes.
func _upload_test_zip() -> Error:
	var file_path := ProjectSettings.globalize_path(TEST_ZIP)
	var file := FileAccess.open(file_path, FileAccess.READ)
	if file == null:
		add_message(EXPORT_MESSAGE_ERROR, "ShipThis", "Cannot read " + file_path)
		return ERR_FILE_NOT_FOUND
	var payload := file.get_buffer(file.get_length())
	var filename := file_path.get_file()
	file.close()

	var head := "--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%s\"\r\nContent-Type: application/zip\r\n\r\n" % [BOUNDARY, filename]
	var tail := "\r\n--%s--\r\n" % BOUNDARY
	var body := PackedByteArray()
	body.append_array(head.to_utf8_buffer())
	body.append_array(payload)
	body.append_array(tail.to_utf8_buffer())

	var client := HTTPClient.new()
	var err := client.connect_to_host(UPLOAD_HOST, UPLOAD_PORT)
	if err != OK:
		return err

	var deadline := Time.get_ticks_msec() + UPLOAD_TIMEOUT_MSEC
	var status := client.get_status()
	while status == HTTPClient.STATUS_CONNECTING or status == HTTPClient.STATUS_RESOLVING:
		if Time.get_ticks_msec() >= deadline:
			return ERR_TIMEOUT
		client.poll()
		OS.delay_msec(10)
		status = client.get_status()
	if status != HTTPClient.STATUS_CONNECTED:
		add_message(EXPORT_MESSAGE_ERROR, "ShipThis", "Cannot connect to %s:%d" % [UPLOAD_HOST, UPLOAD_PORT])
		return ERR_CANT_CONNECT

	err = client.request_raw(
		HTTPClient.METHOD_POST,
		UPLOAD_PATH,
		["Content-Type: multipart/form-data; boundary=%s" % BOUNDARY],
		body
	)
	if err != OK:
		add_message(EXPORT_MESSAGE_ERROR, "ShipThis", "Upload failed to start: %s" % err)
		return err

	status = client.get_status()
	while status == HTTPClient.STATUS_REQUESTING:
		if Time.get_ticks_msec() >= deadline:
			return ERR_TIMEOUT
		client.poll()
		OS.delay_msec(10)
		status = client.get_status()
	if status != HTTPClient.STATUS_BODY and status != HTTPClient.STATUS_CONNECTED:
		add_message(EXPORT_MESSAGE_ERROR, "ShipThis", "Upload failed: HTTP client status %d" % status)
		return ERR_CONNECTION_ERROR

	var response := PackedByteArray()
	while status == HTTPClient.STATUS_BODY:
		if Time.get_ticks_msec() >= deadline:
			return ERR_TIMEOUT
		client.poll()
		var chunk := client.read_response_body_chunk()
		if chunk.is_empty():
			OS.delay_msec(1)
		else:
			response.append_array(chunk)
		status = client.get_status()

	var code := client.get_response_code()
	client.close()
	if code != 200:
		var message := "Upload failed with HTTP %d" % code
		add_message(EXPORT_MESSAGE_ERROR, "ShipThis", message)
		print("[ShipThis] ", message)
		return ERR_QUERY_FAILED

	var success := "Uploaded %s (%d bytes): %s" % [filename, payload.size(), response.get_string_from_utf8()]
	add_message(EXPORT_MESSAGE_INFO, "ShipThis", success)
	print("[ShipThis] ", success)
	return OK


func _export_blocking(path: String, seconds: float) -> Error:
	var start := Time.get_ticks_msec()
	var end := start + int(seconds * 1000)
	var step := 0
	while Time.get_ticks_msec() < end:
		OS.delay_msec(250)
		step += 1
		if step % 4 == 0:
			print("[ShipThis] blocking build %d%%" % int((Time.get_ticks_msec() - start) * 100.0 / (end - start)))
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		add_message(EXPORT_MESSAGE_ERROR, "ShipThis", "Could not write " + path)
		return ERR_CANT_CREATE
	file.store_string("Fake %s build from the ShipThis mock (blocking mode).\n" % target)
	file.close()
	add_message(EXPORT_MESSAGE_INFO, "ShipThis", "Build finished: " + path)
	return OK


# One-click deploy: a "Ship" item in the run bar's deploy menu.

func _get_options_count() -> int:
	return 1


func _get_option_label(_device: int) -> String:
	return "Ship %s build (mock)" % target


func _get_option_tooltip(_device: int) -> String:
	return "Upload the project and build it in the cloud (fake)."


func _get_option_icon(_device: int) -> Texture2D:
	return _get_logo()


func _poll_export() -> bool:
	return false


func _run(preset: EditorExportPreset, _device: int, _debug_flags: int) -> Error:
	var ext := "aab" if target == "Android" else "ipa"
	var path := ProjectSettings.globalize_path("res://build/oneclick.%s" % ext)
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var seconds: float = preset.get_or_env("mock/build_seconds", "")
	plugin.start_job(target, path, seconds)
	return OK

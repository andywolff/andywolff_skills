"""RenderDoc backend adapter for Impeller frame debugging.

Produces canonical Impeller frame summaries, event inspections, pixel histories,
and PNG attachment exports from RenderDoc (.rdc) captures, and performs headless
Linux Vulkan/OpenGLES captures against Impeller executables.
"""

from __future__ import annotations

import atexit
import json
import os
from pathlib import Path
import shutil
import signal
import tempfile
import time
from typing import Any


_WINDOWS_DLL_HANDLES: list[Any] = []
_REGISTERED_WINDOWS_DLL_DIRS: set[Path] = set()


def _is_windows() -> bool:
  return os.name == "nt"


def _renderdoc_lib_filename() -> str:
  return "renderdoc.dll" if _is_windows() else "librenderdoc.so"


def _candidate_renderdoc_dirs(raw_dirs: list[str]) -> list[Path]:
  """Resolves candidate directories, including parent dir for Windows pymodules/."""
  out: list[Path] = []
  seen: set[Path] = set()
  for raw_dir in raw_dirs:
    cleaned = raw_dir.strip()
    if len(cleaned) >= 2 and cleaned[0] == '"' and cleaned[-1] == '"':
      cleaned = cleaned[1:-1]
    if not cleaned:
      continue
    try:
      resolved = Path(cleaned).expanduser().resolve()
      if not resolved.is_dir():
        continue
    except OSError:
      continue
    for d in (resolved, resolved.parent):
      if d not in seen:
        seen.add(d)
        out.append(d)
  return out


def _register_windows_dll_dirs() -> None:
  """Registers RenderDoc DLL directories for Python 3.8+ on Windows."""
  if not _is_windows() or not hasattr(os, "add_dll_directory"):
    return
  lib_name = _renderdoc_lib_filename()
  raw_dirs = [os.environ.get("RENDERDOC_PYTHON_DIR", "")]
  raw_dirs.extend(os.environ.get("PYTHONPATH", "").split(os.pathsep))
  for candidate_dir in _candidate_renderdoc_dirs(raw_dirs):
    if candidate_dir in _REGISTERED_WINDOWS_DLL_DIRS:
      continue
    try:
      if (candidate_dir / lib_name).is_file():
        _WINDOWS_DLL_HANDLES.append(os.add_dll_directory(str(candidate_dir)))
        _REGISTERED_WINDOWS_DLL_DIRS.add(candidate_dir)
    except OSError:
      continue


def _import_renderdoc():
  _register_windows_dll_dirs()
  try:
    import renderdoc as rd  # type: ignore

    return rd
  except ImportError as exc:
    expected = (
        "renderdoc.pyd and renderdoc.dll"
        if os.name == "nt"
        else "renderdoc.so and librenderdoc.so"
    )
    raise RuntimeError(
        "Could not import 'renderdoc' Python module. Ensure PYTHONPATH includes "
        f"the directory containing {expected}."
    ) from exc


def _find_librenderdoc(rd: Any) -> Path | None:
  lib_name = _renderdoc_lib_filename()
  raw_dirs: list[str] = []
  mod_file = getattr(rd, "__file__", None)
  if mod_file:
    try:
      raw_dirs.append(str(Path(mod_file).resolve().parent))
    except OSError:
      pass
  raw_dirs.append(os.environ.get("RENDERDOC_PYTHON_DIR", ""))
  raw_dirs.extend(os.environ.get("PYTHONPATH", "").split(os.pathsep))
  for candidate_dir in _candidate_renderdoc_dirs(raw_dirs):
    candidate = candidate_dir / lib_name
    try:
      if candidate.is_file():
        return candidate
    except OSError:
      continue
  return None


def _write_hermetic_vk_layer(tmp_dir: Path, librenderdoc: Path) -> Path:
  """Writes a temporary Vulkan implicit layer manifest for RenderDoc."""
  manifest = {
      "file_format_version": "1.1.2",
      "layer": {
          "name": "VK_LAYER_RENDERDOC_Capture",
          "type": "GLOBAL",
          "library_path": str(librenderdoc),
          "api_version": "1.3.131",
          "implementation_version": "39",
          "description": "Debugging capture layer for RenderDoc",
          "functions": {
              "vkNegotiateLoaderLayerInterfaceVersion": (
                  "VK_LAYER_RENDERDOC_CaptureNegotiateLoaderLayerInterfaceVersion"
              ),
              "vkGetInstanceProcAddr": (
                  "VK_LAYER_RENDERDOC_CaptureGetInstanceProcAddr"
              ),
              "vkGetDeviceProcAddr": (
                  "VK_LAYER_RENDERDOC_CaptureGetDeviceProcAddr"
              ),
          },
          "pre_instance_functions": {
              "vkEnumerateInstanceExtensionProperties": (
                  "VK_LAYER_RENDERDOC_CaptureEnumerateInstanceExtensionProperties"
              )
          },
          "instance_extensions": [
              {"name": "VK_EXT_debug_utils", "spec_version": "1"}
          ],
          "device_extensions": [
              {
                  "name": "VK_EXT_debug_marker",
                  "spec_version": "4",
                  "entrypoints": [
                      "vkDebugMarkerSetObjectTagEXT",
                      "vkDebugMarkerSetObjectNameEXT",
                      "vkCmdDebugMarkerBeginEXT",
                      "vkCmdDebugMarkerEndEXT",
                      "vkCmdDebugMarkerInsertEXT",
                  ],
              },
              {
                  "name": "VK_EXT_tooling_info",
                  "spec_version": "1",
                  "entrypoints": ["vkGetPhysicalDeviceToolPropertiesEXT"],
              },
          ],
          "enable_environment": {"ENABLE_VULKAN_RENDERDOC_CAPTURE": "1"},
          "disable_environment": {"DISABLE_VULKAN_RENDERDOC_CAPTURE": "1"},
      },
  }
  manifest_path = tmp_dir / "renderdoc_capture.json"
  manifest_path.write_text(json.dumps(manifest, indent=2), encoding="utf-8")
  return manifest_path


def check_environment() -> dict[str, Any]:
  """Checks RenderDoc Python availability and host tooling."""
  result: dict[str, Any] = {
      "backend": "renderdoc",
      "xvfb_run": shutil.which("xvfb-run"),
      "adb": shutil.which("adb"),
      "ok": False,
  }
  try:
    rd = _import_renderdoc()
    result["version"] = rd.GetVersionString()
    lib_path = _find_librenderdoc(rd)
    result["librenderdoc"] = str(lib_path) if lib_path else None
    info = rd.VulkanLayerRegistrationInfo()
    result["vulkan_layer_needs_registration"] = bool(
        rd.NeedVulkanLayerRegistration(info)
    )
    result["ok"] = True
  except Exception as exc:  # pylint: disable=broad-except
    result["error"] = str(exc)
  return result


def capture_frames(
    executable: str,
    workdir: str,
    cmdline: str,
    output_prefix: str,
    *,
    count: int = 1,
    skip_frames: int = 1,
    timeout_sec: float = 30.0,
    env_overrides: dict[str, str] | None = None,
    use_swiftshader: bool = True,
) -> dict[str, Any]:
  """Launches an Impeller binary under RenderDoc and captures frames."""
  rd = _import_renderdoc()
  exe_path = Path(executable).resolve()
  work_path = Path(workdir).resolve()
  out_prefix_path = Path(output_prefix).resolve()
  out_prefix_path.parent.mkdir(parents=True, exist_ok=True)

  tmp_layer_dir = Path(tempfile.mkdtemp(prefix="impeller_rd_layer_"))
  _ensure_replay_initialised(rd)
  pid = 0
  try:
    env_mods: list[Any] = []
    lib_rd = _find_librenderdoc(rd)

    def _add_env(
        name: str, value: str, mod_type: Any = None, sep: Any = None
    ) -> None:
      mod = rd.EnvironmentModification()
      mod.name = name
      mod.value = value
      mod.mod = mod_type if mod_type is not None else rd.EnvMod.Set
      mod.sep = sep if sep is not None else rd.EnvSep.NoSep
      env_mods.append(mod)

    if lib_rd is not None:
      sibling_manifest = lib_rd.parent / "renderdoc.json"
      if sibling_manifest.is_file():
        layer_dir = lib_rd.parent
      else:
        _write_hermetic_vk_layer(tmp_layer_dir, lib_rd)
        layer_dir = tmp_layer_dir
      _add_env(
          "VK_ADD_IMPLICIT_LAYER_PATH",
          str(layer_dir),
          rd.EnvMod.Append,
          rd.EnvSep.Platform,
      )
      _add_env("ENABLE_VULKAN_RENDERDOC_CAPTURE", "1")

    if use_swiftshader:
      icd = work_path / "vk_swiftshader_icd.json"
      if icd.is_file():
        _add_env("VK_ICD_FILENAMES", str(icd))
        _add_env("VK_DRIVER_FILES", str(icd))
      vk_data = work_path / "vulkan-data"
      if vk_data.is_dir():
        _add_env(
            "VK_LAYER_PATH",
            str(vk_data),
            rd.EnvMod.Append,
            rd.EnvSep.Platform,
        )

    if env_overrides:
      for k, v in env_overrides.items():
        _add_env(k, v)

    opts = rd.GetDefaultCaptureOptions()
    opts.allowVSync = False
    opts.captureCallstacks = False
    opts.apiValidation = False

    res = rd.ExecuteAndInject(
        str(exe_path),
        str(work_path),
        cmdline,
        env_mods,
        str(out_prefix_path),
        opts,
        False,
    )
    if res.result != rd.ResultCode.Succeeded or res.ident == 0:
      raise RuntimeError(
          f"ExecuteAndInject failed: status={res.result}, ident={res.ident}"
      )

    tc = None
    for _ in range(50):
      tc = rd.CreateTargetControl("", res.ident, "impeller-frame-debug", True)
      if tc is not None and tc.Connected():
        break
      time.sleep(0.1)

    if tc is None or not tc.Connected():
      raise RuntimeError(
          f"Could not connect to RenderDoc target control on ident {res.ident}"
      )

    pid = tc.GetPID()
    total_needed = skip_frames + count
    tc.TriggerCapture(total_needed)

    apis: list[str] = []
    all_captures: list[dict[str, Any]] = []
    deadline = time.time() + timeout_sec
    while time.time() < deadline and tc.Connected():
      msg = tc.ReceiveMessage(None)
      if msg.type == rd.TargetControlMessageType.NewCapture:
        all_captures.append({
            "frame_number": int(msg.newCapture.frameNumber),
            "path": str(msg.newCapture.path),
        })
        if len(all_captures) >= total_needed:
          break
      elif msg.type == rd.TargetControlMessageType.RegisterAPI:
        apis.append(str(msg.apiUse.name))
      elif msg.type == rd.TargetControlMessageType.Disconnected:
        break
      time.sleep(0.05)

    tc.Shutdown()

    if pid:
      try:
        os.kill(pid, signal.SIGTERM)
      except OSError:
        pass
      if os.name == "nt":
        # On Windows, os.kill(SIGTERM) invokes TerminateProcess immediately;
        # clear pid so finally cannot kill a recycled PID.
        pid = 0

    kept = all_captures[skip_frames : skip_frames + count]
    discarded = all_captures[:skip_frames]
    for item in discarded:
      try:
        Path(item["path"]).unlink(missing_ok=True)
      except OSError:
        pass

    if not kept:
      raise RuntimeError(
          f"No frames captured within {timeout_sec}s "
          f"(apis={apis}, total_received={len(all_captures)})"
      )

    return {
        "backend": "renderdoc",
        "executable": str(exe_path),
        "cmdline": cmdline,
        "apis": apis,
        "captures": kept,
    }
  finally:
    if pid:
      try:
        os.kill(pid, getattr(signal, "SIGKILL", signal.SIGTERM))
      except OSError:
        pass
    shutil.rmtree(tmp_layer_dir, ignore_errors=True)


def capture_socket(
    host: str,
    port: int,
    *,
    count: int = 1,
    skip_frames: int = 1,
    timeout_sec: float = 30.0,
) -> dict[str, Any]:
  """Connects to an already-running RenderDoc target control socket and captures frames."""
  rd = _import_renderdoc()
  _ensure_replay_initialised(rd)

  tc = None
  for _ in range(50):
    tc = rd.CreateTargetControl(host, port, "impeller-frame-debug", True)
    if tc is not None and tc.Connected():
      break
    time.sleep(0.2)

  if tc is None or not tc.Connected():
    raise RuntimeError(
        f"Could not connect to RenderDoc target control at {host}:{port}"
    )

  try:
    total_needed = skip_frames + count
    tc.TriggerCapture(total_needed)

    apis: list[str] = []
    all_captures: list[dict[str, Any]] = []
    deadline = time.time() + timeout_sec
    while time.time() < deadline and tc.Connected():
      msg = tc.ReceiveMessage(None)
      if msg.type == rd.TargetControlMessageType.NewCapture:
        all_captures.append({
            "frame_number": int(msg.newCapture.frameNumber),
            "remote_path": str(msg.newCapture.path),
        })
        if len(all_captures) >= total_needed:
          break
      elif msg.type == rd.TargetControlMessageType.RegisterAPI:
        apis.append(str(msg.apiUse.name))
      elif msg.type == rd.TargetControlMessageType.Disconnected:
        break
      time.sleep(0.05)

    kept = all_captures[skip_frames : skip_frames + count]
    if not kept:
      raise RuntimeError(
          f"No frames captured from {host}:{port} within {timeout_sec}s "
          f"(apis={apis}, total_received={len(all_captures)})"
      )

    return {
        "backend": "renderdoc",
        "target": str(tc.GetTarget()),
        "apis": apis,
        "captures": kept,
    }
  finally:
    tc.Shutdown()


_REPLAY_INITIALISED = False


def _ensure_replay_initialised(rd: Any) -> None:
  global _REPLAY_INITIALISED  # pylint: disable=global-statement
  if not _REPLAY_INITIALISED:
    rd.InitialiseReplay(rd.GlobalEnvironment(), [])
    _REPLAY_INITIALISED = True
    atexit.register(rd.ShutdownReplay)


class _WarmSession:
  """Holds a live RenderDoc replay controller open across multiple queries."""

  def __init__(
      self,
      session_id: str,
      capture_path: str,
      rd: Any,
      cap: Any,
      remote: Any,
      controller: Any,
      remote_url: str | None = None,
      remote_path: str | None = None,
  ):
    self.session_id = session_id
    self.capture_path = capture_path
    self.rd = rd
    self.cap = cap
    self.remote = remote
    self.controller = controller
    self.remote_url = remote_url
    self.remote_path = remote_path
    self.overview_cache: dict[str, Any] | None = None

  def close(self) -> None:
    if self.controller is not None:
      self.controller.Shutdown()
      self.controller = None
    if self.remote is not None:
      self.remote.ShutdownConnection()
      self.remote = None
    if self.cap is not None:
      self.cap.Shutdown()
      self.cap = None


_WARM_SESSIONS: dict[str, _WarmSession] = {}
_NEXT_SESSION_NUM = 1


def _open_controller(
    capture_path: str,
    *,
    remote_url: str | None = None,
    remote_path: str | None = None,
) -> tuple[Any, Any, Any, Any]:
  rd = _import_renderdoc()
  _ensure_replay_initialised(rd)
  if remote_url and remote_path:
    status, remote = rd.CreateRemoteServerConnection(remote_url)
    if status != rd.ResultCode.Succeeded or remote is None:
      raise RuntimeError(
          f"Failed to connect to RenderDoc remote server at {remote_url}: {status}"
      )
    status, controller = remote.OpenCapture(
        rd.RemoteServer.NoPreference,
        remote_path,
        rd.ReplayOptions(),
        None,
    )
    if status != rd.ResultCode.Succeeded or controller is None:
      remote.ShutdownConnection()
      raise RuntimeError(
          f"Failed to open remote capture {remote_path} on {remote_url}: {status}"
      )
    return rd, None, remote, controller

  cap = rd.OpenCaptureFile()
  status = cap.OpenFile(capture_path, "", None)
  if status != rd.ResultCode.Succeeded:
    cap.Shutdown()
    raise RuntimeError(f"Failed to open capture {capture_path}: {status}")
  status, controller = cap.OpenCapture(rd.ReplayOptions(), None)
  if status != rd.ResultCode.Succeeded:
    cap.Shutdown()
    raise RuntimeError(f"Failed to open replay for {capture_path}: {status}")
  return rd, cap, None, controller


def open_session(
    capture_path: str,
    *,
    remote_url: str | None = None,
    remote_path: str | None = None,
) -> dict[str, Any]:
  global _NEXT_SESSION_NUM  # pylint: disable=global-statement
  resolved = str(Path(capture_path).resolve())
  rd, cap, remote, controller = _open_controller(
      resolved, remote_url=remote_url, remote_path=remote_path
  )
  sid = f"s{_NEXT_SESSION_NUM}"
  _NEXT_SESSION_NUM += 1
  warm = _WarmSession(
      sid, resolved, rd, cap, remote, controller, remote_url, remote_path
  )
  _WARM_SESSIONS[sid] = warm
  ov = overview(resolved, session_id=sid)
  warm.overview_cache = ov
  return {
      "session_id": sid,
      "capture_path": resolved,
      "graphics_api": ov["graphics_api"],
      "remote_url": remote_url,
      "remote_path": remote_path,
      "summary": ov["summary"],
  }


def close_session(session_id: str) -> dict[str, Any]:
  warm = _WARM_SESSIONS.pop(session_id, None)
  if warm is None:
    raise RuntimeError(f"Unknown session_id: {session_id}")
  warm.close()
  return {"closed": session_id}


def list_sessions() -> dict[str, Any]:
  return {
      "sessions": [
          {
              "session_id": s.session_id,
              "capture_path": s.capture_path,
              "remote_url": s.remote_url,
              "remote_path": s.remote_path,
          }
          for s in _WARM_SESSIONS.values()
      ]
  }


class _ReplaySession:
  """Context manager for opening and closing a local, remote, or warm replay."""

  def __init__(
      self,
      capture_path: str,
      *,
      remote_url: str | None = None,
      remote_path: str | None = None,
      session_id: str | None = None,
  ):
    self.capture_path = str(Path(capture_path).resolve())
    self.remote_url = remote_url
    self.remote_path = remote_path
    self.session_id = session_id
    self.rd = None
    self.cap = None
    self.remote = None
    self.controller = None

  def __enter__(self):
    if self.session_id is not None:
      warm = _WARM_SESSIONS.get(self.session_id)
      if warm is None:
        raise RuntimeError(f"Unknown session_id: {self.session_id}")
      return warm.rd, warm.cap, warm.controller

    self.rd, self.cap, self.remote, self.controller = _open_controller(
        self.capture_path,
        remote_url=self.remote_url,
        remote_path=self.remote_path,
    )
    return self.rd, self.cap, self.controller

  def __exit__(self, exc_type, exc, tb):
    if self.session_id is not None:
      return
    if self.controller is not None:
      self.controller.Shutdown()
    if self.remote is not None:
      self.remote.ShutdownConnection()
    if self.cap is not None:
      self.cap.Shutdown()


def _resource_name_map(controller: Any) -> dict[str, str]:
  return {str(r.resourceId): r.name for r in controller.GetResources()}


def _enum_name(enum_cls: Any, val: Any) -> str:
  for name in dir(enum_cls):
    if name.startswith("_"):
      continue
    try:
      if getattr(enum_cls, name) == val:
        return name
    except Exception:  # pylint: disable=broad-except
      continue
  return str(val)


def _walk_actions(
    actions: Any,
    sf: Any,
    rd: Any,
    marker_stack: list[str],
    out: list[dict[str, Any]],
) -> None:
  for a in actions:
    name = a.GetName(sf)
    flags = a.flags
    is_marker = bool(flags & rd.ActionFlags.PushMarker)
    is_begin_pass = bool(flags & rd.ActionFlags.BeginPass)
    next_stack = marker_stack + ([name] if (is_marker or is_begin_pass) else [])

    entry = {
        "eid": int(a.eventId),
        "action_id": int(a.actionId),
        "name": name,
        "markers": list(marker_stack),
        "is_draw": bool(flags & rd.ActionFlags.Drawcall),
        "is_clear": bool(flags & rd.ActionFlags.Clear),
        "is_copy": bool(flags & rd.ActionFlags.Copy),
        "is_resolve": bool(flags & rd.ActionFlags.Resolve),
        "is_dispatch": bool(flags & rd.ActionFlags.Dispatch),
        "is_present": bool(flags & rd.ActionFlags.Present),
        "is_begin_pass": is_begin_pass,
        "num_indices": int(a.numIndices),
        "num_instances": int(a.numInstances),
        "outputs": [
            str(oid) for oid in a.outputs if oid != rd.ResourceId.Null()
        ],
        "depth_out": (
            str(a.depthOut) if a.depthOut != rd.ResourceId.Null() else None
        ),
    }
    out.append(entry)
    if a.children:
      _walk_actions(a.children, sf, rd, next_stack, out)


def _group_render_passes(
    flat_actions: list[dict[str, Any]],
    res_names: dict[str, str],
) -> list[dict[str, Any]]:
  """Groups flat actions into actual GPU render passes by pass/target boundaries."""
  passes: list[dict[str, Any]] = []
  current: dict[str, Any] | None = None
  current_targets: tuple[Any, ...] | None = None

  def _finalize(p: dict[str, Any]) -> None:
    if p["draw_count"] > 0 or p["clear_count"] > 0:
      if p["color_targets"]:
        p["label"] = p["color_targets"][0]["name"]
      elif p["depth_target"]:
        p["label"] = p["depth_target"]["name"]
      passes.append(p)

  for a in flat_actions:
    if not (
        a["is_draw"]
        or a["is_clear"]
        or a["is_resolve"]
        or a["is_begin_pass"]
    ):
      continue

    outputs = tuple(a["outputs"])
    depth_out = a["depth_out"]
    targets = (outputs, depth_out)

    # Start a new pass on explicit BeginPass or when non-empty targets change.
    starts_new = a["is_begin_pass"] or (
        current is None
        or (targets != current_targets and (outputs or depth_out))
    )

    if starts_new:
      if current is not None:
        _finalize(current)
      current_targets = targets if (outputs or depth_out) else None
      current = {
          "index": len(passes),
          "label": a["name"],
          "start_eid": a["eid"],
          "end_eid": a["eid"],
          "last_draw_eid": a["eid"] if a["is_draw"] else None,
          "draw_count": 1 if a["is_draw"] else 0,
          "clear_count": 1 if a["is_clear"] else 0,
          "resolve_count": 1 if a["is_resolve"] else 0,
          "color_targets": [
              {"id": oid, "name": res_names.get(oid, oid)} for oid in outputs
          ],
          "depth_target": (
              {"id": depth_out, "name": res_names.get(depth_out, depth_out)}
              if depth_out
              else None
          ),
          "draws": (
              [{"eid": a["eid"], "name": a["name"], "markers": a["markers"]}]
              if a["is_draw"]
              else []
          ),
      }
    else:
      assert current is not None
      if current_targets is None and (outputs or depth_out):
        current_targets = targets
        current["color_targets"] = [
            {"id": oid, "name": res_names.get(oid, oid)} for oid in outputs
        ]
        current["depth_target"] = (
            {"id": depth_out, "name": res_names.get(depth_out, depth_out)}
            if depth_out
            else None
        )
      current["end_eid"] = a["eid"]
      if a["is_draw"]:
        current["draw_count"] += 1
        current["last_draw_eid"] = a["eid"]
        current["draws"].append(
            {"eid": a["eid"], "name": a["name"], "markers": a["markers"]}
        )
      if a["is_clear"]:
        current["clear_count"] += 1
      if a["is_resolve"]:
        current["resolve_count"] += 1

  if current is not None:
    _finalize(current)
  return passes


def overview(
    capture_path: str,
    *,
    remote_url: str | None = None,
    remote_path: str | None = None,
    session_id: str | None = None,
) -> dict[str, Any]:
  """Builds the canonical Impeller frame overview JSON from a .rdc capture."""
  if session_id is not None:
    warm = _WARM_SESSIONS.get(session_id)
    if warm is not None and warm.overview_cache is not None:
      return warm.overview_cache
  with _ReplaySession(
      capture_path,
      remote_url=remote_url,
      remote_path=remote_path,
      session_id=session_id,
  ) as (rd, _, controller):
    sf = controller.GetStructuredFile()
    api_props = controller.GetAPIProperties()
    res_names = _resource_name_map(controller)

    flat_actions: list[dict[str, Any]] = []
    _walk_actions(controller.GetRootActions(), sf, rd, [], flat_actions)
    passes = _group_render_passes(flat_actions, res_names)

    textures = []
    total_texture_bytes = 0
    for t in controller.GetTextures():
      tid = str(t.resourceId)
      tbytes = int(t.byteSize)
      total_texture_bytes += tbytes
      textures.append({
          "id": tid,
          "name": res_names.get(tid, tid),
          "width": int(t.width),
          "height": int(t.height),
          "depth": int(t.depth),
          "mips": int(t.mips),
          "ms_samp": int(t.msSamp),
          "format": t.format.Name(),
          "byte_size": tbytes,
      })

    buffers = []
    total_buffer_bytes = 0
    for b in controller.GetBuffers():
      bid = str(b.resourceId)
      bbytes = int(b.length)
      total_buffer_bytes += bbytes
      buffers.append({
          "id": bid,
          "name": res_names.get(bid, bid),
          "byte_size": bbytes,
      })

    draw_actions = [a for a in flat_actions if a["is_draw"]]
    return {
        "schema_version": 1,
        "backend": "renderdoc",
        "capture_path": str(Path(capture_path).resolve()),
        "graphics_api": _enum_name(rd.GraphicsAPI, api_props.pipelineType),
        "summary": {
            "render_pass_count": len(passes),
            "draw_call_count": len(draw_actions),
            "clear_count": sum(1 for a in flat_actions if a["is_clear"]),
            "copy_count": sum(1 for a in flat_actions if a["is_copy"]),
            "resolve_count": sum(1 for a in flat_actions if a["is_resolve"]),
            "texture_count": len(textures),
            "total_texture_bytes": total_texture_bytes,
            "buffer_count": len(buffers),
            "total_buffer_bytes": total_buffer_bytes,
        },
        "render_passes": passes,
        "textures": textures,
        "buffers": buffers,
    }


def _find_action_by_eid(
    actions: list[dict[str, Any]], eid: int
) -> dict[str, Any] | None:
  for a in actions:
    if a["eid"] == eid:
      return a
  return None


def _serialize_shader_vars(rd: Any, variables: Any) -> list[dict[str, Any]]:
  out = []
  for v in variables:
    vtype = _enum_name(rd.VarType, v.type)
    item: dict[str, Any] = {"name": v.name, "type": vtype}
    if v.members:
      item["members"] = _serialize_shader_vars(rd, v.members)
    else:
      rows = int(v.rows)
      cols = int(v.columns)
      count = max(1, rows * cols)
      if "Float" in vtype or "Half" in vtype:
        vals = [round(float(v.value.f32v[i]), 6) for i in range(min(count, 16))]
      elif "SInt" in vtype:
        vals = [int(v.value.s32v[i]) for i in range(min(count, 16))]
      else:
        vals = [int(v.value.u32v[i]) for i in range(min(count, 16))]
      item["value"] = vals[0] if len(vals) == 1 else vals
    out.append(item)
  return out


def inspect_event(
    capture_path: str,
    eid: int,
    *,
    include_disasm: bool = False,
    remote_url: str | None = None,
    remote_path: str | None = None,
    session_id: str | None = None,
) -> dict[str, Any]:
  """Inspects pipeline state, uniforms, and shaders at a specific Event ID."""
  with _ReplaySession(
      capture_path,
      remote_url=remote_url,
      remote_path=remote_path,
      session_id=session_id,
  ) as (rd, _, controller):
    sf = controller.GetStructuredFile()
    res_names = _resource_name_map(controller)
    flat_actions: list[dict[str, Any]] = []
    _walk_actions(controller.GetRootActions(), sf, rd, [], flat_actions)
    action = _find_action_by_eid(flat_actions, eid)
    if action is None:
      raise RuntimeError(f"Event ID {eid} not found in {capture_path}")

    controller.SetFrameEvent(eid, True)
    pipe = controller.GetPipelineState()
    api_type = controller.GetAPIProperties().pipelineType

    vp = pipe.GetViewport(0)
    sc = pipe.GetScissor(0)
    blends = []
    for b in pipe.GetColorBlends():
      blends.append({
          "enabled": bool(b.enabled),
          "color_blend": {
              "src": _enum_name(rd.BlendMultiplier, b.colorBlend.source),
              "dst": _enum_name(rd.BlendMultiplier, b.colorBlend.destination),
              "op": _enum_name(rd.BlendOperation, b.colorBlend.operation),
          },
          "alpha_blend": {
              "src": _enum_name(rd.BlendMultiplier, b.alphaBlend.source),
              "dst": _enum_name(rd.BlendMultiplier, b.alphaBlend.destination),
              "op": _enum_name(rd.BlendOperation, b.alphaBlend.operation),
          },
          "write_mask": int(b.writeMask),
      })

    depth_stencil: dict[str, Any] = {}
    if api_type == rd.GraphicsAPI.Vulkan:
      vk = controller.GetVulkanPipelineState()
      ds = vk.depthStencil
      depth_stencil = {
          "depth_test_enable": bool(ds.depthTestEnable),
          "depth_write_enable": bool(ds.depthWriteEnable),
          "depth_function": _enum_name(rd.CompareFunction, ds.depthFunction),
          "stencil_test_enable": bool(ds.stencilTestEnable),
          "front_face": {
              "func": _enum_name(rd.CompareFunction, ds.frontFace.function),
              "fail_op": _enum_name(rd.StencilOperation, ds.frontFace.failOperation),
              "depth_fail_op": _enum_name(rd.StencilOperation, ds.frontFace.depthFailOperation),
              "pass_op": _enum_name(rd.StencilOperation, ds.frontFace.passOperation),
              "ref": int(ds.frontFace.reference),
              "compare_mask": int(ds.frontFace.compareMask),
              "write_mask": int(ds.frontFace.writeMask),
          },
      }
    elif api_type == rd.GraphicsAPI.OpenGL:
      gl = controller.GetGLPipelineState()
      depth_stencil = {
          "depth_test_enable": bool(gl.depthState.depthEnable),
          "depth_write_enable": bool(gl.depthState.depthWrites),
          "depth_function": _enum_name(rd.CompareFunction, gl.depthState.depthFunction),
          "stencil_test_enable": bool(gl.stencilState.stencilEnable),
          "front_face": {
              "func": _enum_name(rd.CompareFunction, gl.stencilState.frontFace.function),
              "ref": int(gl.stencilState.frontFace.reference),
          },
      }

    shaders: dict[str, Any] = {}
    for stage_name, stage in [
        ("vertex", rd.ShaderStage.Vertex),
        ("fragment", rd.ShaderStage.Fragment),
        ("compute", rd.ShaderStage.Compute),
    ]:
      shader_id = pipe.GetShader(stage)
      if shader_id == rd.ResourceId.Null():
        continue
      refl = pipe.GetShaderReflection(stage)
      entry_point = pipe.GetShaderEntryPoint(stage)
      stage_info: dict[str, Any] = {
          "id": str(shader_id),
          "name": res_names.get(str(shader_id), str(shader_id)),
          "entry_point": entry_point,
          "constant_buffers": [],
      }
      if refl is not None:
        pipe_id = pipe.GetGraphicsPipelineObject()
        for cb_idx, cb in enumerate(refl.constantBlocks):
          try:
            cb_bind = pipe.GetConstantBlock(stage, cb_idx, 0)
            cb_vars = controller.GetCBufferVariableContents(
                pipe_id,
                shader_id,
                stage,
                entry_point,
                cb_idx,
                cb_bind.descriptor.resource,
                cb_bind.descriptor.byteOffset,
                cb_bind.descriptor.byteSize,
            )
            stage_info["constant_buffers"].append({
                "name": cb.name,
                "variables": _serialize_shader_vars(rd, cb_vars),
            })
          except Exception as exc:  # pylint: disable=broad-except
            stage_info["constant_buffers"].append(
                {"name": cb.name, "error": str(exc)}
            )
        if include_disasm:
          targets = controller.GetDisassemblyTargets(True)
          target = targets[0] if targets else ""
          stage_info["disassembly"] = controller.DisassembleShader(
              pipe_id, refl, target
          )
      shaders[stage_name] = stage_info

    return {
        "schema_version": 1,
        "backend": "renderdoc",
        "eid": eid,
        "action": action,
        "viewport": {
            "x": float(vp.x),
            "y": float(vp.y),
            "width": float(vp.width),
            "height": float(vp.height),
            "min_depth": float(vp.minDepth),
            "max_depth": float(vp.maxDepth),
        },
        "scissor": {
            "x": int(sc.x),
            "y": int(sc.y),
            "width": int(sc.width),
            "height": int(sc.height),
            "enabled": bool(sc.enabled),
        },
        "depth_stencil": depth_stencil,
        "color_blends": blends,
        "shaders": shaders,
    }


def _find_target_texture_for_eid(
    controller: Any, rd: Any, eid: int | None, texture_id: str | None
) -> tuple[Any, int]:
  sf = controller.GetStructuredFile()
  flat_actions: list[dict[str, Any]] = []
  _walk_actions(controller.GetRootActions(), sf, rd, [], flat_actions)

  if eid is None:
    draws = [a for a in flat_actions if a["is_draw"] and a["outputs"]]
    if not draws:
      raise RuntimeError("No draw calls with color outputs found in capture.")
    eid = draws[-1]["eid"]

  controller.SetFrameEvent(eid, True)
  if texture_id:
    for t in controller.GetTextures():
      if str(t.resourceId) == texture_id:
        return t.resourceId, eid
    raise RuntimeError(f"Texture {texture_id} not found in capture.")

  pipe = controller.GetPipelineState()
  outputs = pipe.GetOutputTargets()
  for out in outputs:
    if out.resource != rd.ResourceId.Null():
      return out.resource, eid
  raise RuntimeError(f"No bound color target at EID {eid}.")


def _format_pixel_value(val: Any) -> list[float]:
  return [round(float(val.floatValue[i]), 6) for i in range(4)]


def pixel_history(
    capture_path: str,
    x: int,
    y: int,
    *,
    eid: int | None = None,
    texture_id: str | None = None,
    remote_url: str | None = None,
    remote_path: str | None = None,
    session_id: str | None = None,
) -> dict[str, Any]:
  """Traces every draw call affecting pixel (x, y) on a target texture."""
  with _ReplaySession(
      capture_path,
      remote_url=remote_url,
      remote_path=remote_path,
      session_id=session_id,
  ) as (rd, _, controller):
    sf = controller.GetStructuredFile()
    res_names = _resource_name_map(controller)
    flat_actions: list[dict[str, Any]] = []
    _walk_actions(controller.GetRootActions(), sf, rd, [], flat_actions)
    action_by_eid = {a["eid"]: a for a in flat_actions}

    tex_res_id, resolved_eid = _find_target_texture_for_eid(
        controller, rd, eid, texture_id
    )
    sub = rd.Subresource(0, 0, 0)
    mods = controller.PixelHistory(
        tex_res_id, x, y, sub, rd.CompType.Typeless
    )

    events = []
    for m in mods:
      ev_id = int(m.eventId)
      act = action_by_eid.get(ev_id)
      events.append({
          "eid": ev_id,
          "name": act["name"] if act else f"EID {ev_id}",
          "markers": act["markers"] if act else [],
          "passed": bool(m.Passed()),
          "failed_reasons": {
              "scissor": bool(m.scissorClipped),
              "backface": bool(m.backfaceCulled),
              "depth_clip": bool(m.depthClipped),
              "depth_test": bool(m.depthTestFailed),
              "stencil_test": bool(m.stencilTestFailed),
              "shader_discard": bool(m.shaderDiscarded),
              "sample_masked": bool(m.sampleMasked),
          },
          "pre_mod": {
              "rgba": _format_pixel_value(m.preMod.col),
              "depth": round(float(m.preMod.depth), 6),
              "stencil": int(m.preMod.stencil),
          },
          "shader_out": {
              "rgba": _format_pixel_value(m.shaderOut.col),
              "depth": round(float(m.shaderOut.depth), 6),
          },
          "post_mod": {
              "rgba": _format_pixel_value(m.postMod.col),
              "depth": round(float(m.postMod.depth), 6),
              "stencil": int(m.postMod.stencil),
          },
      })

    return {
        "schema_version": 1,
        "backend": "renderdoc",
        "capture_path": str(Path(capture_path).resolve()),
        "x": x,
        "y": y,
        "reference_eid": resolved_eid,
        "texture": {
            "id": str(tex_res_id),
            "name": res_names.get(str(tex_res_id), str(tex_res_id)),
        },
        "events": events,
    }


def dump_attachments(
    capture_path: str,
    output_dir: str,
    *,
    eids: list[int] | None = None,
    all_passes: bool = False,
    all_rts: bool = False,
    remote_url: str | None = None,
    remote_path: str | None = None,
    session_id: str | None = None,
) -> dict[str, Any]:
  """Exports bound color attachments at target EIDs to PNG files."""
  out_path = Path(output_dir).resolve()
  out_path.mkdir(parents=True, exist_ok=True)

  with _ReplaySession(
      capture_path,
      remote_url=remote_url,
      remote_path=remote_path,
      session_id=session_id,
  ) as (rd, _, controller):
    sf = controller.GetStructuredFile()
    res_names = _resource_name_map(controller)
    flat_actions: list[dict[str, Any]] = []
    _walk_actions(controller.GetRootActions(), sf, rd, [], flat_actions)
    passes = _group_render_passes(flat_actions, res_names)

    target_eids: list[tuple[int, str]] = []
    if eids:
      for e in eids:
        target_eids.append((e, f"eid_{e}"))
    elif all_passes:
      for p in passes:
        e = p["last_draw_eid"] or p["end_eid"]
        safe_label = "".join(
            c if c.isalnum() or c in ("-", "_") else "_"
            for c in p["label"][:40]
        ).strip("_")
        target_eids.append((e, f"pass_{p['index']:02d}_eid_{e}_{safe_label}"))
    else:
      draws = [a for a in flat_actions if a["is_draw"] and a["outputs"]]
      if not draws:
        raise RuntimeError("No draw calls with color outputs found in capture.")
      last = draws[-1]
      target_eids.append((last["eid"], f"final_eid_{last['eid']}"))

    exported = []
    for ev_id, stem in target_eids:
      controller.SetFrameEvent(ev_id, True)
      pipe = controller.GetPipelineState()
      outputs = [
          o for o in pipe.GetOutputTargets() if o.resource != rd.ResourceId.Null()
      ]
      if not all_rts and outputs:
        outputs = outputs[:1]
      for idx, out in enumerate(outputs):
        texsave = rd.TextureSave()
        texsave.resourceId = out.resource
        texsave.destType = rd.FileType.PNG
        texsave.mip = 0
        texsave.slice.sliceIndex = 0
        texsave.alpha = rd.AlphaMapping.Preserve
        suffix = f"_rt{idx}" if len(outputs) > 1 else ""
        png_path = out_path / f"{stem}{suffix}.png"
        ok = controller.SaveTexture(texsave, str(png_path))
        exported.append({
            "eid": ev_id,
            "rt_index": idx,
            "texture_id": str(out.resource),
            "texture_name": res_names.get(str(out.resource), str(out.resource)),
            "png_path": str(png_path),
            "saved": bool(ok),
        })

    return {
        "schema_version": 1,
        "backend": "renderdoc",
        "capture_path": str(Path(capture_path).resolve()),
        "output_dir": str(out_path),
        "exported": exported,
    }


def _run_daemon() -> int:
  """Runs a stateful newline-delimited JSON RPC loop over stdin/stdout."""
  import sys

  proto_out = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8")
  sys.stdout = sys.stderr

  def _send(obj: dict[str, Any]) -> None:
    proto_out.write(json.dumps(obj) + "\n")
    proto_out.flush()

  try:
    for line in sys.stdin:
      line = line.strip()
      if not line:
        continue
      req_id = None
      try:
        req = json.loads(line)
        req_id = req.get("id")
        op = req.get("op")
        params = req.get("params") or {}

        if op == "ping":
          result: Any = {"ok": True}
        elif op == "check":
          result = check_environment()
        elif op == "open":
          result = open_session(
              params["capture_path"],
              remote_url=params.get("remote_url"),
              remote_path=params.get("remote_path"),
          )
        elif op == "close":
          result = close_session(params["session_id"])
        elif op == "list":
          result = list_sessions()
        elif op == "overview":
          sid = params["session_id"]
          warm = _WARM_SESSIONS.get(sid)
          if warm is None:
            raise RuntimeError(f"Unknown session_id: {sid}")
          result = overview(warm.capture_path, session_id=sid)
        elif op == "inspect":
          sid = params["session_id"]
          warm = _WARM_SESSIONS.get(sid)
          if warm is None:
            raise RuntimeError(f"Unknown session_id: {sid}")
          result = inspect_event(
              warm.capture_path,
              int(params["eid"]),
              include_disasm=bool(params.get("include_disasm", False)),
              session_id=sid,
          )
        elif op == "pixel_history":
          sid = params["session_id"]
          warm = _WARM_SESSIONS.get(sid)
          if warm is None:
            raise RuntimeError(f"Unknown session_id: {sid}")
          result = pixel_history(
              warm.capture_path,
              int(params["x"]),
              int(params["y"]),
              eid=int(params["eid"]) if params.get("eid") is not None else None,
              texture_id=params.get("texture_id"),
              session_id=sid,
          )
        elif op == "dump":
          sid = params["session_id"]
          warm = _WARM_SESSIONS.get(sid)
          if warm is None:
            raise RuntimeError(f"Unknown session_id: {sid}")
          raw_eids = params.get("eids")
          eids = [int(e) for e in raw_eids] if raw_eids else None
          result = dump_attachments(
              warm.capture_path,
              params["output_dir"],
              eids=eids,
              all_passes=bool(params.get("all_passes", False)),
              all_rts=bool(params.get("all_rts", False)),
              session_id=sid,
          )
        elif op == "shutdown":
          for sid in list(_WARM_SESSIONS.keys()):
            _WARM_SESSIONS.pop(sid).close()
          _send({"id": req_id, "ok": True, "result": {"shutdown": True}})
          break
        else:
          raise RuntimeError(f"Unknown daemon op: {op}")

        _send({"id": req_id, "ok": True, "result": result})
      except Exception as exc:  # pylint: disable=broad-except
        _send({"id": req_id, "ok": False, "error": str(exc)})
  finally:
    for sid in list(_WARM_SESSIONS.keys()):
      try:
        _WARM_SESSIONS.pop(sid).close()
      except Exception:  # pylint: disable=broad-except
        pass
    proto_out.close()
  return 0


def _cli_main() -> int:
  import argparse
  import sys

  if len(sys.argv) >= 2 and sys.argv[1] == "--daemon":
    return _run_daemon()

  parser = argparse.ArgumentParser(description="Thin RenderDoc Python bridge.")
  parser.add_argument("--result-file", required=True)
  sub = parser.add_subparsers(dest="command", required=True)

  sub.add_parser("check")

  p_cap = sub.add_parser("capture")
  p_cap.add_argument("--exe", required=True)
  p_cap.add_argument("--workdir", default=None)
  p_cap.add_argument("--args", default="")
  p_cap.add_argument("--output-prefix", required=True)
  p_cap.add_argument("--count", type=int, default=1)
  p_cap.add_argument("--skip-frames", type=int, default=1)
  p_cap.add_argument("--timeout", type=float, default=30.0)
  p_cap.add_argument("--no-swiftshader", action="store_true")
  p_cap.add_argument("--env", action="append", default=[])

  p_sock = sub.add_parser("capture-socket")
  p_sock.add_argument("--host", default="127.0.0.1")
  p_sock.add_argument("--port", type=int, required=True)
  p_sock.add_argument("--count", type=int, default=1)
  p_sock.add_argument("--skip-frames", type=int, default=1)
  p_sock.add_argument("--timeout", type=float, default=30.0)

  p_ov = sub.add_parser("overview")
  p_ov.add_argument("capture")
  p_ov.add_argument("--remote-url", default=None)
  p_ov.add_argument("--remote-path", default=None)

  p_ins = sub.add_parser("inspect")
  p_ins.add_argument("capture")
  p_ins.add_argument("--eid", type=int, required=True)
  p_ins.add_argument("--disasm", action="store_true")
  p_ins.add_argument("--remote-url", default=None)
  p_ins.add_argument("--remote-path", default=None)

  p_px = sub.add_parser("pixel-history")
  p_px.add_argument("capture")
  p_px.add_argument("--x", type=int, required=True)
  p_px.add_argument("--y", type=int, required=True)
  p_px.add_argument("--eid", type=int, default=None)
  p_px.add_argument("--texture", default=None)
  p_px.add_argument("--remote-url", default=None)
  p_px.add_argument("--remote-path", default=None)

  p_dump = sub.add_parser("dump")
  p_dump.add_argument("capture")
  p_dump.add_argument("--out-dir", required=True)
  p_dump.add_argument("--eids", default=None)
  p_dump.add_argument("--all-passes", action="store_true")
  p_dump.add_argument("--all-rts", action="store_true")
  p_dump.add_argument("--remote-url", default=None)
  p_dump.add_argument("--remote-path", default=None)

  args = parser.parse_args()
  if args.command == "check":
    data = check_environment()
  elif args.command == "capture":
    workdir = args.workdir or str(Path(args.exe).resolve().parent)
    env_map: dict[str, str] = {}
    for item in args.env:
      k, v = item.split("=", 1)
      env_map[k] = v
    data = capture_frames(
        args.exe,
        workdir,
        args.args,
        args.output_prefix,
        count=args.count,
        skip_frames=args.skip_frames,
        timeout_sec=args.timeout,
        env_overrides=env_map,
        use_swiftshader=not args.no_swiftshader,
    )
  elif args.command == "capture-socket":
    data = capture_socket(
        args.host,
        args.port,
        count=args.count,
        skip_frames=args.skip_frames,
        timeout_sec=args.timeout,
    )
  elif args.command == "overview":
    data = overview(
        args.capture,
        remote_url=args.remote_url,
        remote_path=args.remote_path,
    )
  elif args.command == "inspect":
    data = inspect_event(
        args.capture,
        args.eid,
        include_disasm=args.disasm,
        remote_url=args.remote_url,
        remote_path=args.remote_path,
    )
  elif args.command == "pixel-history":
    data = pixel_history(
        args.capture,
        args.x,
        args.y,
        eid=args.eid,
        texture_id=args.texture,
        remote_url=args.remote_url,
        remote_path=args.remote_path,
    )
  elif args.command == "dump":
    eids = (
        [int(x.strip()) for x in args.eids.split(",") if x.strip()]
        if args.eids
        else None
    )
    data = dump_attachments(
        args.capture,
        args.out_dir,
        eids=eids,
        all_passes=args.all_passes,
        all_rts=args.all_rts,
        remote_url=args.remote_url,
        remote_path=args.remote_path,
    )
  else:
    return 1

  out_path = Path(args.result_file)
  out_path.parent.mkdir(parents=True, exist_ok=True)
  out_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
  return 0


if __name__ == "__main__":
  raise SystemExit(_cli_main())

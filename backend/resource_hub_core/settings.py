"""``settings.json`` model and store.

Mirrors ``_normalize_settings`` (``resource_hub.pyw:1829``): unknown or invalid
values fall back to defaults rather than raising, so a hand-edited settings file
can never brick the app.
"""

from __future__ import annotations

from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any, Mapping
from urllib.parse import urlparse

from .normalize import parse_hotkey_id
from .storage import CorruptDataError, JsonFileStore

DEFAULT_LANGUAGE = "zh"
DEFAULT_HOTKEY_ID = "Ctrl + Alt + Space"
#: One key opens the quick panel; pressing it again while the panel is open
#: switches between the sites and folders trees (Phase 28). Alt+Space is the
#: launcher convention (PowerToys Run) and does not steal a common edit shortcut.
DEFAULT_QUICK_PANEL_HOTKEY_ID = "Alt + Space"
SUPPORTED_LANGUAGES = frozenset({"zh", "en"})

#: Phase 33: quick panel ordering modes.
QUICK_PANEL_ORDERS = ("manual", "grouped", "frequent")

#: Phase 37: main window layout. Grid is the default; the last choice is kept.
VIEW_LAYOUTS = ("list", "grid")

#: Phase 22: DeepSeek-compatible AI category suggestions (opt-in, off by default).
DEFAULT_AI_BASE_URL = "https://api.deepseek.com"
DEFAULT_AI_MODEL = "deepseek-chat"

#: What deleting a link does with the matching browser bookmark (Phase 18):
#: ``ask`` = ask per delete, ``remove`` = also queue a browser removal,
#: ``keep`` = delete locally only.
DELETE_MODES = ("ask", "remove", "keep")
DEFAULT_BOOKMARK_DELETE_MODE = "ask"


def _normalize_ai_base_url(raw: Any) -> str:
    """Keep only plain http/https base URLs; anything else falls back.

    The URL is stored as typed (minus surrounding whitespace) so a user-entered
    path such as ``https://api.deepseek.com/v1`` keeps working: the client only
    appends ``/chat/completions``. ``urlparse`` raises for a few malformed
    inputs (e.g. a broken IPv6 literal), which must never brick settings load.
    """
    if not isinstance(raw, str):
        return DEFAULT_AI_BASE_URL
    value = raw.strip()
    if not value or any(char.isspace() for char in value):
        return DEFAULT_AI_BASE_URL
    try:
        parsed = urlparse(value)
    except ValueError:
        return DEFAULT_AI_BASE_URL
    scheme = parsed.scheme.lower()
    if scheme not in ("http", "https") or not parsed.netloc:
        return DEFAULT_AI_BASE_URL
    # urllib dispatches on the lowercase scheme; keep the rest untouched.
    return f"{scheme}:{value.split(':', 1)[1]}"


def _normalize_ai_model(raw: Any) -> str:
    """Trim the model name; missing/empty input keeps the default."""
    if not isinstance(raw, str):
        return DEFAULT_AI_MODEL
    return raw.strip() or DEFAULT_AI_MODEL


@dataclass(frozen=True, slots=True)
class Settings:
    language: str = DEFAULT_LANGUAGE
    global_hotkey_enabled: bool = True
    global_hotkey_id: str = DEFAULT_HOTKEY_ID
    quick_panel_hotkey_id: str = DEFAULT_QUICK_PANEL_HOTKEY_ID
    #: Quick panel row order: manual = flat in the stored order (the same
    #: order the main window shows, so dragging in the HUD reorders both);
    #: grouped = under category headers; frequent = ranked by usage.
    quick_panel_order: str = "manual"
    #: Phase 37: main window layout: "grid" (default) or "list".
    view_layout: str = "grid"
    #: Mouse side buttons (XBUTTON1/2) open the quick panels. Off by default:
    #: the hook swallows the back/forward buttons system-wide.
    mouse_side_buttons_enabled: bool = False
    launch_at_startup: bool = False
    bookmark_sync_enabled: bool = True
    bookmark_custom_dir: str = ""
    bookmark_delete_mode: str = DEFAULT_BOOKMARK_DELETE_MODE
    # Phase 19: Explorer right-click entry "添加到抽屉" (HKCU only).
    shell_context_menu_enabled: bool = True
    # Phase 22: AI (DeepSeek-compatible) category suggestions. The API key is
    # never part of settings.json — it lives in the DPAPI-encrypted key file.
    ai_enabled: bool = False
    ai_base_url: str = DEFAULT_AI_BASE_URL
    ai_model: str = DEFAULT_AI_MODEL

    def to_json(self) -> dict[str, Any]:
        return {
            "language": self.language,
            "globalHotkeyEnabled": self.global_hotkey_enabled,
            "globalHotkeyId": self.global_hotkey_id,
            "quickPanelHotkeyId": self.quick_panel_hotkey_id,
            "quickPanelOrder": self.quick_panel_order,
            "viewLayout": self.view_layout,
            "mouseSideButtonsEnabled": self.mouse_side_buttons_enabled,
            "launchAtStartup": self.launch_at_startup,
            "bookmarkSyncEnabled": self.bookmark_sync_enabled,
            "bookmarkCustomDir": self.bookmark_custom_dir,
            "bookmarkDeleteMode": self.bookmark_delete_mode,
            "shellContextMenuEnabled": self.shell_context_menu_enabled,
            "aiEnabled": self.ai_enabled,
            "aiBaseUrl": self.ai_base_url,
            "aiModel": self.ai_model,
        }

    @classmethod
    def normalize(cls, raw: Any) -> Settings:
        settings = cls()
        if not isinstance(raw, Mapping):
            return settings

        language = raw.get("language")
        if language in SUPPORTED_LANGUAGES:
            settings = replace(settings, language=str(language))

        enabled = raw.get("globalHotkeyEnabled")
        if isinstance(enabled, bool):
            settings = replace(settings, global_hotkey_enabled=enabled)

        mouse_buttons = raw.get("mouseSideButtonsEnabled")
        if isinstance(mouse_buttons, bool):
            settings = replace(
                settings, mouse_side_buttons_enabled=mouse_buttons
            )

        hotkey_id = raw.get("globalHotkeyId")
        parsed = parse_hotkey_id(str(hotkey_id)) if hotkey_id is not None else None
        if parsed:
            settings = replace(settings, global_hotkey_id=parsed[0])

        quick_panel_id = raw.get("quickPanelHotkeyId")
        parsed = (
            parse_hotkey_id(str(quick_panel_id))
            if quick_panel_id is not None
            else None
        )
        if parsed:
            settings = replace(settings, quick_panel_hotkey_id=parsed[0])

        startup = raw.get("launchAtStartup")
        if isinstance(startup, bool):
            settings = replace(settings, launch_at_startup=startup)

        bookmark_enabled = raw.get("bookmarkSyncEnabled")
        if isinstance(bookmark_enabled, bool):
            settings = replace(settings, bookmark_sync_enabled=bookmark_enabled)

        # No existence check: the directory is only read when a sync runs, and a
        # hand-edited path that no longer exists must not break startup.
        custom_dir = raw.get("bookmarkCustomDir")
        if isinstance(custom_dir, str):
            settings = replace(settings, bookmark_custom_dir=custom_dir.strip())

        delete_mode = raw.get("bookmarkDeleteMode")
        if isinstance(delete_mode, str) and delete_mode.strip() in DELETE_MODES:
            settings = replace(settings, bookmark_delete_mode=delete_mode.strip())

        shell_menu = raw.get("shellContextMenuEnabled")
        if isinstance(shell_menu, bool):
            settings = replace(settings, shell_context_menu_enabled=shell_menu)

        panel_order = raw.get("quickPanelOrder")
        if isinstance(panel_order, str) and panel_order.strip() in QUICK_PANEL_ORDERS:
            settings = replace(settings, quick_panel_order=panel_order.strip())
        else:
            # Files written by v1.3-v1.5 carry the two-state switch instead.
            legacy_grouped = raw.get("quickPanelGrouped")
            if isinstance(legacy_grouped, bool):
                settings = replace(
                    settings,
                    quick_panel_order="grouped" if legacy_grouped else "manual",
                )

        view_layout = raw.get("viewLayout")
        if isinstance(view_layout, str) and view_layout.strip() in VIEW_LAYOUTS:
            settings = replace(settings, view_layout=view_layout.strip())

        # Phase 22. The API key is deliberately *not* a settings field: a key in
        # settings.json would be plaintext, so it lives in AiKeyStore instead.
        ai_enabled = raw.get("aiEnabled")
        if isinstance(ai_enabled, bool):
            settings = replace(settings, ai_enabled=ai_enabled)

        settings = replace(
            settings, ai_base_url=_normalize_ai_base_url(raw.get("aiBaseUrl"))
        )
        settings = replace(settings, ai_model=_normalize_ai_model(raw.get("aiModel")))

        return settings


class SettingsStore:
    """Loads and saves ``settings.json`` next to the executable."""

    def __init__(self, path: Path) -> None:
        self._store = JsonFileStore(path)

    @property
    def path(self) -> Path:
        return self._store.path

    def load(self) -> Settings:
        """Return current settings; defaults when the file is absent or unreadable.

        A corrupt ``settings.json`` must never stop the backend from starting:
        unlike ``sites.json`` / ``folders.json`` (which have an explicit
        read-only corrupt mode) settings only carry preferences, so falling back
        to defaults is safe. The broken file is left untouched for manual repair
        — this is the contract promised by the module docstring.

        Note: a UTF-8 BOM is *not* valid JSON for :mod:`json`; a hand-edited
        file saved as "UTF-8 with BOM" lands here (found while packaging).
        """
        try:
            raw = self._store.load_or_none()
        except CorruptDataError:
            return Settings()
        return Settings.normalize(raw)

    def ensure_exists(self) -> Settings:
        """Persist defaults when the file is missing (first run)."""
        if not self.path.exists():
            settings = Settings()
            self.save(settings)
            return settings
        return self.load()

    def save(self, settings: Settings) -> None:
        self._store.save(settings.to_json())

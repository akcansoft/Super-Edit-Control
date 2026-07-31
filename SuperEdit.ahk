/*
=============================================================
SuperEdit Class for AutoHotkey v2
=============================================================
Version: 1.1.0
Date: 2026-08-01
=============================================================
For detailed information, see the README.md file.
Github repo: https://github.com/mesutakcan/Super-Edit-Control
=============================================================
Inspired by akcanSoft superText ActiveX Control
https://github.com/mesutakcan/superText-ActiveX-Control
=============================================================
Mesut Akcan
github.com/mesutakcan
youtube.com/mesutakcan
=============================================================
*/

#Requires AutoHotkey v2.0

class SuperEdit {
	static MODE_ALL := 0
	static MODE_NUMERIC := 1   ; digits 0-9 + single decimal point
	static MODE_ALPHA := 2     ; unicode letters only
	static MODE_UPPER := 3     ; auto uppercase (locale-aware)
	static MODE_LOWER := 4     ; auto lowercase (locale-aware)
	static MODE_SENTENCE := 5  ; sentence case
	static MODE_TITLE := 6     ; title case (first letter of each word)

	; LCMAP flags
	static LCMAP_LOWERCASE := 0x00000100
	static LCMAP_UPPERCASE := 0x00000200
	static LCMAP_LINGUISTIC_CASING := 0x01000000

	; Locale prefix (first 2 chars of BCP-47) -> allowed letter pattern for ModeAlpha.
	; ExcludeChars can further restrict within this set (e.g. Turkish QWX).
	; Unknown locales fall back to all Unicode letters.
	static _LocaleLetterPatterns := Map(
		"tr", "[abcçdefgğhıijklmnoöprsştuüvyzABCÇDEFGĞHIİJKLMNOÖPRSŞTUÜVYZ]",
		"en", "[a-zA-Z]",
		"de", "[a-zA-ZäöüßÄÖÜ]",
		"fr", "[a-zA-ZàâæçéèêëîïôœùûüÿÀÂÆÇÉÈÊËÎÏÔŒÙÛÜŸ]",
		"es", "[a-zA-ZáéíóúüñÁÉÍÓÚÜÑ]",
		"pt", "[a-zA-ZáâãàçéêíóôõúÁÂÃÀÇÉÊÍÓÔÕÚ]",
		"it", "[a-zA-ZàèéìíîòóùúÀÈÉÌÍÎÒÓÙÚ]",
		"pl", "[a-zA-ZąćęłńóśźżĄĆĘŁŃÓŚŹŻ]",
		"ru", "[\p{Cyrillic}]",
		"ar", "[\p{Arabic}]",
		"el", "[\p{Greek}]"
	)

	; initialText : optional initial text for the control
	; locale      : BCP-47 locale name, e.g. "tr-TR"; "" = auto-detect from keyboard
	__New(gui, opts := "", placeholder := "", initialText := "", locale := "") {

		this._initialized := false ; once true, __Set no longer allows creating new "_xxx" fields (typo guard)
		this._mode := 0
		this._normalBg := "FFFFFF"
		this._normalFg := "000000"
		this._focusBg := "fffd76"
		this._focusFg := "b30000"
		this._useFocusColors := true
		this._maxLen := 0
		this._readOnly := false
		this._enterToTab := true
		this._inInternalEdit := false ; true while we're writing a value back ourselves (skip re-normalizing it)
		this._userSetBg := false      ; true once the caller has explicitly chosen a bg color
		this._excludeChars := ""
		this._pendingSurrogate := 0   ; buffered high surrogate, waiting for its matching low surrogate
		this._placeholder := placeholder
		this._locale := locale        ; "" = auto-detect current input language

		fullOpts := opts
		optBg := this._ExtractOptionColor(fullOpts, "Background")
		if (optBg != "") {
			this._userSetBg := true
			this._normalBg := optBg
		}
		optFg := this._ExtractOptionColor(fullOpts, "c")
		if (optFg != "")
			this._normalFg := optFg

		; Detect ReadOnly inside opts (e.g. "x10 y10 w200 ReadOnly") so the
		; control starts out styled correctly before .ReadOnly is ever set.
		if (this._HasOption(fullOpts, "ReadOnly"))
			this._readOnly := true

		this.ctrl := gui.Add("Edit", fullOpts)
		this.hwnd := this.ctrl.Hwnd
		SuperEdit.Instances[this.hwnd] := this
		this._destroyed := false

		; Cleanup on the GUI's "Close" event (best-effort/early). Not relied
		; on for correctness — see WM_NCDESTROY handling in _SubclassProc,
		; which is the guaranteed cleanup path (also covers Gui.Destroy()).
		gui.OnEvent("Close", this._onGuiClose := (*) => this.Destroy())

		if (placeholder != "")
			SendMessage(0x1501, 1, StrPtr(placeholder), this.hwnd) ; EM_SETCUEBANNER

		if (initialText != "")
			this.ctrl.Value := initialText

		; Apply the standard Windows readonly background if ReadOnly was set
		; via opts and no custom background was given.
		if (this._readOnly && !this._userSetBg) {
			roColor := this._GetSysColorHex(15) ; COLOR_BTNFACE
			this._ApplyColors(roColor, this._normalFg)
			; _normalBg stays "FFFFFF" so removing ReadOnly later restores white.
		}

		this.ctrl.OnEvent("Focus", this._OnFocus.Bind(this))
		this.ctrl.OnEvent("LoseFocus", this._OnLostFocus.Bind(this))
		this.ctrl.OnEvent("Change", this._OnCtrlChange.Bind(this))

		if !SuperEdit._Registered {
			; WM_KEYDOWN / WM_CHAR via AHK OnMessage (reliable for these).
			; WM_PASTE is NOT hooked this way — it misses context-menu paste,
			; so each instance subclasses its own HWND for that instead.
			OnMessage(0x0100, (wp, lp, m, h) => SuperEdit._HandleMessage(wp, lp, m, h)) ; WM_KEYDOWN
			OnMessage(0x0102, (wp, lp, m, h) => SuperEdit._HandleMessage(wp, lp, m, h)) ; WM_CHAR
			SuperEdit._Registered := true
		}

		; Subclass this Edit control so context-menu Paste and window
		; destruction can be caught reliably at the Windows level.
		_inst := this
		this._subclassProc := CallbackCreate(
			(hwnd, msg, wp, lp, id, ref) => SuperEdit._SubclassProc(_inst, hwnd, msg, wp, lp, id, ref),
			"F", 6
		)
		ok := DllCall("SetWindowSubclass",
			"Ptr", this.hwnd,
			"Ptr", this._subclassProc,
			"UPtr", this.hwnd,
			"UPtr", 0)
		if !ok {
			; Undo everything registered so far instead of leaving a
			; half-constructed instance behind.
			CallbackFree(this._subclassProc)
			this._subclassProc := 0
			SuperEdit.Instances.Delete(this.hwnd)
			throw Error("SetWindowSubclass failed for control.", -1, "hwnd=" this.hwnd)
		}

		this._initialized := true
	}

	static Instances := Map()
	static _Registered := false

	; Windows subclass callback for this control's HWND.
	static _SubclassProc(inst, hwnd, msg, wParam, lParam, idSubclass, refData) {
		if (msg = 0x0302) { ; WM_PASTE — catches all paste sources, including the right-click menu
			if (inst._mode != 0)
				return inst._DoPaste()
		}

		; WM_NCDESTROY fires whenever this control's window handle is being
		; destroyed — Close event, Gui.Destroy(), or the control alone being
		; destroyed. This is the guaranteed place to clean up.
		if (msg = 0x0082)
			inst.Destroy(true)

		return DllCall("DefSubclassProc", "Ptr", hwnd, "UInt", msg, "UPtr", wParam, "Ptr", lParam, "UPtr")
	}

	static _HandleMessage(wParam, lParam, msg, hwnd) {
		if SuperEdit.Instances.Has(hwnd) {
			inst := SuperEdit.Instances[hwnd]
			if (msg = 0x0100) ; WM_KEYDOWN
				return inst._OnWMKeyDown(wParam, lParam, msg, hwnd)
			if (msg = 0x0102) ; WM_CHAR
				return inst._OnWMChar(wParam, lParam, msg, hwnd)
			if (msg = 0x0302) ; WM_PASTE
				return inst._OnWMPaste(wParam, lParam, msg, hwnd)
		}
	}

	; Forward unknown properties/methods/events to the wrapped Edit control.
	__Get(name, params) {
		if (!ObjHasOwnProp(this, "ctrl") || name = "ctrl")
			throw PropertyError("Unknown property", -1, name)
		return this.ctrl.%name%
	}

	__Set(name, params, value) {
		if (SubStr(name, 1, 1) = "_" || name = "ctrl" || name = "hwnd") {
			if ObjHasOwnProp(this, name) {
				this.%name% := value
				return value
			}
			; A brand-new "_xxx" field is only expected during construction.
			; Afterward, treat it as a typo instead of silently creating dead state.
			if (ObjHasOwnProp(this, "_initialized") && this._initialized)
				throw PropertyError("Unknown internal property (typo?): " name, -1, name)
			this.DefineProp(name, { Value: value })
			return value
		}

		if (!ObjHasOwnProp(this, "ctrl"))
			throw PropertyError("Unknown property", -1, name)
		return this.ctrl.%name% := value
	}

	__Call(name, params) {
		if (!ObjHasOwnProp(this, "ctrl"))
			throw Error("Control is not initialized yet.")
		return this.ctrl.%name%(params*)
	}

	; -------------------------------------------------------
	; VALUE
	; -------------------------------------------------------
	Value {
		get => this.ctrl.Value
		set => (this.ctrl.Value := value)
	}

	Clear() => (this.ctrl.Value := "")

	NumValue { ; Number(Value), or 0 if not numeric
		get {
			v := this.ctrl.Value
			return IsNumber(v) ? Number(v) : 0
		}
	}

	; -------------------------------------------------------
	; INPUT MODE
	; -------------------------------------------------------
	; Raw mode switch — does NOT normalize the control's existing text.
	; Use the Mode...() methods below if you want that (on by default there).
	InputMode {
		get => this._mode
		set {
			if (!IsInteger(value) || value < 0 || value > 6)
				throw ValueError("InputMode must be an integer between 0 and 6.", -1, value)
			this._pendingSurrogate := 0 ; discard a partial character from the previous mode
			this._mode := value
		}
	}

	; Each Mode...() method normalizes the control's existing text by
	; default, so switching modes doesn't leave stale content behind that
	; violates the new mode. Pass normalize:=false to only filter future input.
	ModeAll() {
		this._pendingSurrogate := 0
		this._mode := 0
	}
	ModeNumeric(normalize := true) {
		this._pendingSurrogate := 0
		this._mode := 1
		if normalize
			this._ApplyNormalizationToCurrentValue()
	}
	ModeAlpha(locale := "", normalize := true) {
		this._pendingSurrogate := 0
		this._mode := 2
		if (locale != "")
			this._locale := locale
		if normalize
			this._ApplyNormalizationToCurrentValue()
	}
	ModeUpper(locale := "", normalize := true) {
		this._pendingSurrogate := 0
		this._mode := 3
		if (locale != "")
			this._locale := locale
		if normalize
			this._ApplyNormalizationToCurrentValue()
	}
	ModeLower(locale := "", normalize := true) {
		this._pendingSurrogate := 0
		this._mode := 4
		if (locale != "")
			this._locale := locale
		if normalize
			this._ApplyNormalizationToCurrentValue()
	}
	ModeSentence(locale := "", normalize := true) {
		this._pendingSurrogate := 0
		this._mode := 5
		if (locale != "")
			this._locale := locale
		if normalize
			this._ApplyNormalizationToCurrentValue()
	}
	ModeTitle(locale := "", normalize := true) {
		this._pendingSurrogate := 0
		this._mode := 6
		if (locale != "")
			this._locale := locale
		if normalize
			this._ApplyNormalizationToCurrentValue()
	}

	; -------------------------------------------------------
	; LOCALE
	; -------------------------------------------------------
	Locale {
		get => (this._locale != "" ? this._locale : this._GetInputLocaleName())
		set => (this._locale := value)
	}

	; Characters to block in ModeAlpha. Case-sensitive.
	; e.g. e.ExcludeChars := "QWXqwx"
	ExcludeChars {
		get => this._excludeChars
		set => (this._excludeChars := value)
	}

	; -------------------------------------------------------
	; COLORS
	; -------------------------------------------------------
	SetNormalColors(bgHex, fgHex) {
		this._useFocusColors := true
		this._userSetBg := true
		this._normalBg := bgHex
		this._normalFg := fgHex
		this._ApplyColors(bgHex, fgHex)
	}

	SetFocusColors(bgHex, fgHex) {
		this._useFocusColors := true
		this._focusBg := bgHex
		this._focusFg := fgHex
	}

	EnableFocusColors(enabled := true) => (this._useFocusColors := !!enabled)

	_ApplyColors(bgHex, fgHex) {
		this.ctrl.Opt("Background" . bgHex)
		this.ctrl.Opt("c" . fgHex)
	}

	; -------------------------------------------------------
	; PROPERTIES
	; -------------------------------------------------------
	MaxLength {
		get => this._maxLen
		set {
			if (!IsInteger(value) || value < 0)
				throw ValueError("MaxLength must be a non-negative integer.", -1, value)
			this._maxLen := value
			SendMessage(0x00C5, value, 0, this.hwnd) ; EM_LIMITTEXT
		}
	}

	ReadOnly {
		get => this._readOnly
		set {
			this._readOnly := !!value
			SendMessage(0x00CF, this._readOnly ? 1 : 0, 0, this.hwnd) ; EM_SETREADONLY
			; If no custom background was set, mirror the system ReadOnly color.
			if (!this._userSetBg) {
				if (this._readOnly) {
					roColor := this._GetSysColorHex(15) ; COLOR_BTNFACE
					this._ApplyColors(roColor, this._normalFg)
				} else {
					this._ApplyColors(this._normalBg, this._normalFg)
				}
			}
		}
	}

	EnterToTab {
		get => this._enterToTab
		set => (this._enterToTab := !!value)
	}

	SetPlaceholder(text) {
		this._placeholder := text
		SendMessage(0x1501, 1, StrPtr(text), this.hwnd)
	}

	SetFont(opts, fontName := "") => this.ctrl.SetFont(opts, fontName)

	Enabled {
		get => this.ctrl.Enabled
		set => (this.ctrl.Enabled := value)
	}
	Enable() => (this.ctrl.Enabled := true)
	Disable() => (this.ctrl.Enabled := false)

	Visible {
		get => this.ctrl.Visible
		set => (this.ctrl.Visible := value)
	}
	Show() => (this.ctrl.Visible := true)
	Hide() => (this.ctrl.Visible := false)

	Move(x?, y?, w?, h?) => this.ctrl.Move(x?, y?, w?, h?)
	Focus() => this.ctrl.Focus()
	SelectAll() => SendMessage(0x00B1, 0, -1, this.hwnd)

	ToUpper() => (this.ctrl.Value := this._LCMap(this.ctrl.Value, true))
	ToLower() => (this.ctrl.Value := this._LCMap(this.ctrl.Value, false))

	; -------------------------------------------------------
	; EVENTS
	; -------------------------------------------------------
	OnChange(fn) => this.ctrl.OnEvent("Change", fn)
	OnFocus(fn) => this.ctrl.OnEvent("Focus", fn)
	OnLoseFocus(fn) => this.ctrl.OnEvent("LoseFocus", fn)

	; -------------------------------------------------------
	; INTERNAL - Focus colors
	; -------------------------------------------------------
	_OnFocus(ctrl, info) {
		if (this._useFocusColors && !this._readOnly)
			this._ApplyColors(this._focusBg, this._focusFg)
	}

	_OnLostFocus(ctrl, info) {
		if (this._useFocusColors && !this._readOnly)
			this._ApplyColors(this._normalBg, this._normalFg)
	}

	; -------------------------------------------------------
	; INTERNAL - Locale helpers
	; -------------------------------------------------------
	_GetSystemLocale() {
		buf := Buffer(170, 0)
		if !DllCall("GetUserDefaultLocaleName", "Ptr", buf, "Int", 85, "Int")
			return ""
		return StrGet(buf)
	}

	_GetInputLocaleName() {
		try {
			hwnd := WinActive("A")
			if (hwnd) {
				tid := DllCall("GetWindowThreadProcessId", "Ptr", hwnd, "UInt*", 0, "UInt")
				hkl := DllCall("GetKeyboardLayout", "UInt", tid, "UPtr")
				lcid := hkl & 0xFFFF
				buf := Buffer(170, 0)
				if DllCall("LCIDToLocaleName", "UInt", lcid, "Ptr", buf, "Int", 85, "UInt", 0, "Int")
					return StrGet(buf)
			}
		} catch {
		}
		return this._GetSystemLocale()
	}

	_LCMap(text, toUpper) {
		if (text = "")
			return ""

		flag := (toUpper ? SuperEdit.LCMAP_UPPERCASE : SuperEdit.LCMAP_LOWERCASE) | SuperEdit.LCMAP_LINGUISTIC_CASING
		locale := (this._locale != "") ? this._locale : this._GetInputLocaleName()

		size := DllCall("LCMapStringEx"
			, "Str", locale
			, "UInt", flag
			, "Str", text
			, "Int", -1
			, "Ptr", 0
			, "Int", 0
			, "Ptr", 0, "Ptr", 0, "Ptr", 0
			, "Int")

		if (!size)
			return toUpper ? StrUpper(text) : StrLower(text)

		buf := Buffer(size * 2, 0)
		if !DllCall("LCMapStringEx"
			, "Str", locale
			, "UInt", flag
			, "Str", text
			, "Int", -1
			, "Ptr", buf
			, "Int", size
			, "Ptr", 0, "Ptr", 0, "Ptr", 0
			, "Int")
			return toUpper ? StrUpper(text) : StrLower(text)

		return StrGet(buf)
	}

	; -------------------------------------------------------
	; INTERNAL - Helpers
	; -------------------------------------------------------
	_RejectInput() {
		SoundBeep(1000, 40)
		return 0
	}

	_GetSelStartEnd() {
		sel := SendMessage(0x00B0, 0, 0, this.hwnd) ; EM_GETSEL
		return [
			sel & 0xFFFF,
			(sel >> 16) & 0xFFFF
		]
	}

	_IsLetterChar(ch) => (ch ~= "^\p{L}$")

	; Returns true if `ch` is allowed in ModeAlpha:
	; must be a Unicode letter, match the locale pattern (if any), and not be in ExcludeChars.
	_IsAllowedAlphaChar(ch) {
		if !this._IsLetterChar(ch)
			return false
		if (this._locale != "") {
			prefix := StrLower(SubStr(this._locale, 1, 2))
			if SuperEdit._LocaleLetterPatterns.Has(prefix) {
				pattern := "^" . SuperEdit._LocaleLetterPatterns[prefix] . "$"
				if !(ch ~= pattern)
					return false
			}
		}
		if (this._excludeChars != "" && InStr(this._excludeChars, ch, true))
			return false
		return true
	}

	; colorIndex 15 = COLOR_BTNFACE (readonly/disabled bg), 5 = COLOR_WINDOW (editable bg)
	_GetSysColorHex(colorIndex) {
		rgb := DllCall("GetSysColor", "Int", colorIndex, "UInt")
		r := (rgb & 0xFF)
		g := (rgb >> 8) & 0xFF
		b := (rgb >> 16) & 0xFF
		return Format("{:02X}{:02X}{:02X}", r, g, b)
	}

	; True if `optName` appears as a standalone word in `opts`.
	_HasOption(opts, optName) {
		optLower := StrLower(opts)
		nameLower := StrLower(optName)
		for _, part in StrSplit(optLower, A_Space)
			if (part = nameLower)
				return true
		return false
	}

	_ExtractOptionColor(opts, prefix) {
		if (opts = "")
			return ""

		prefixLen := StrLen(prefix)
		for _, part in StrSplit(opts, A_Space) {
			if (StrLen(part) <= prefixLen)
				continue
			if (StrLower(SubStr(part, 1, prefixLen)) != StrLower(prefix))
				continue
			if (prefix = "c" && StrLower(part) = "center") ; avoid matching "Center" as color prefix "c"
				continue
			return SubStr(part, prefixLen + 1)
		}
		return ""
	}

	_ShouldUpperSentence(textBefore) {
		trimmed := RegExReplace(textBefore, "\s+$")
		if (trimmed = "")
			return true
		last := SubStr(trimmed, StrLen(trimmed), 1)
		return InStr(".?!", last) > 0
	}

	_ShouldUpperTitle(textBefore) {
		if (textBefore = "")
			return true
		last := SubStr(textBefore, StrLen(textBefore), 1)
		return !this._IsLetterChar(last)
	}

	_FilterNumericText(text, existingWithoutSelection := "") {
		result := ""
		loop parse text {
			ch := A_LoopField
			code := Ord(ch)
			isDigit := (code >= 48 && code <= 57)
			isDot := (code = 46)
			if (!isDigit && !isDot)
				continue
			if (isDot && InStr(existingWithoutSelection . result, "."))
				continue
			result .= ch
		}
		return result
	}

	_FilterAlphaText(text) {
		result := ""
		loop parse text {
			ch := A_LoopField
			if this._IsAllowedAlphaChar(ch)
				result .= ch
		}
		return result
	}

	_TransformSentenceText(text, textBefore := "") {
		result := ""
		needUpper := this._ShouldUpperSentence(textBefore)
		loop parse text {
			ch := A_LoopField
			if this._IsLetterChar(ch) {
				result .= needUpper ? this._LCMap(ch, true) : this._LCMap(ch, false)
				needUpper := false
			} else {
				result .= ch
				if (ch ~= "[.?!]")
					needUpper := true
			}
		}
		return result
	}

	_TransformTitleText(text, textBefore := "") {
		result := ""
		needUpper := this._ShouldUpperTitle(textBefore)
		loop parse text {
			ch := A_LoopField
			if this._IsLetterChar(ch) {
				result .= needUpper ? this._LCMap(ch, true) : this._LCMap(ch, false)
				needUpper := false
			} else {
				result .= ch
				needUpper := true
			}
		}
		return result
	}

	; `ch` is always a full character string (not a raw WM_CHAR code unit),
	; so these three also work for supplementary-plane characters (emoji etc.)
	; that arrive as a combined UTF-16 surrogate pair.
	_TransformChar(ch, forceUpper := false, forceLower := false) {
		if (forceUpper || this._mode = 3)
			return this._LCMap(ch, true)
		if (forceLower || this._mode = 4)
			return this._LCMap(ch, false)
		return ch
	}

	_SentenceCaseChar(ch) {
		if !this._IsLetterChar(ch)
			return ch

		sel := this._GetSelStartEnd()
		textBefore := SubStr(this.ctrl.Value, 1, sel[1])
		return this._ShouldUpperSentence(textBefore) ? this._LCMap(ch, true) : this._LCMap(ch, false)
	}

	_TitleCaseChar(ch) {
		if !this._IsLetterChar(ch)
			return ch

		sel := this._GetSelStartEnd()
		textBefore := SubStr(this.ctrl.Value, 1, sel[1])
		return this._ShouldUpperTitle(textBefore) ? this._LCMap(ch, true) : this._LCMap(ch, false)
	}

	_NormalizeWholeValue(text) {
		if (this._mode = 0)
			return text
		if (this._mode = 1)
			return this._FilterNumericText(text)
		if (this._mode = 2)
			return this._FilterAlphaText(text)
		if (this._mode = 3)
			return this._LCMap(text, true)
		if (this._mode = 4)
			return this._LCMap(text, false)
		if (this._mode = 5)
			return this._TransformSentenceText(text)
		if (this._mode = 6)
			return this._TransformTitleText(text)
		return text
	}

	_OnCtrlChange(ctrl, info) {
		if (this._inInternalEdit || this._mode = 0)
			return
		this._ApplyNormalizationToCurrentValue()
	}

	; Re-normalizes the control's current text against the active mode,
	; preserving cursor position. No-op if the value already matches.
	; Shared by _OnCtrlChange and the Mode...() methods.
	_ApplyNormalizationToCurrentValue() {
		current := this.ctrl.Value
		normalized := this._NormalizeWholeValue(current)
		if (normalized = current)
			return

		sel := this._GetSelStartEnd()
		newPos := Min(StrLen(normalized), sel[1])

		this._inInternalEdit := true
		try {
			this.ctrl.Value := normalized
			SendMessage(0x00B1, newPos, newPos, this.hwnd)
		} finally {
			this._inInternalEdit := false
		}
	}

	; -------------------------------------------------------
	; INTERNAL - WM_KEYDOWN / WM_CHAR / WM_PASTE
	; -------------------------------------------------------
	_OnWMKeyDown(wParam, lParam, msg, hwnd) {

		; Enter → Tab
		if (wParam = 13 && this._enterToTab) {
			SetTimer(() => SendInput("{Tab}"), -1)
			return 0
		}

		; Ctrl+V (VK_V = 0x56) — intercepted here since WM_PASTE via
		; OnMessage isn't reliable for child controls.
		if (wParam = 0x56 && GetKeyState("Ctrl", "P")) {
			if (this._mode != 0)
				return this._DoPaste()
			return
		}

		; Shift+Insert (VK_INSERT = 0x2D)
		if (wParam = 0x2D && GetKeyState("Shift", "P")) {
			if (this._mode != 0)
				return this._DoPaste()
			return
		}
	}

	; Unified paste handler, called from WM_KEYDOWN (primary) and WM_PASTE (fallback).
	_DoPaste() {
		if (this._readOnly)
			return 0

		clipText := A_Clipboard
		if (clipText = "")
			return 0

		sel := this._GetSelStartEnd()
		full := this.ctrl.Value
		textBefore := SubStr(full, 1, sel[1])
		textNoSel := SubStr(full, 1, sel[1]) . SubStr(full, sel[2] + 1)

		if (this._mode = 1)
			filtered := this._FilterNumericText(clipText, textNoSel)
		else if (this._mode = 2)
			filtered := this._FilterAlphaText(clipText)
		else if (this._mode = 3)
			filtered := this._LCMap(clipText, true)
		else if (this._mode = 4)
			filtered := this._LCMap(clipText, false)
		else if (this._mode = 5)
			filtered := this._TransformSentenceText(clipText, textBefore)
		else if (this._mode = 6)
			filtered := this._TransformTitleText(clipText, textBefore)
		else
			filtered := clipText

		this._inInternalEdit := true ; block _OnCtrlChange from re-normalizing what we just inserted
		try
			SendMessage(0x00C2, 1, StrPtr(filtered), this.hwnd) ; EM_REPLACESEL
		finally
			this._inInternalEdit := false

		return 0 ; block default paste
	}

	_OnWMChar(wParam, lParam, msg, hwnd) {

		if (this._readOnly && wParam >= 32)
			return this._RejectInput()

		if (wParam < 32)
			return

		if (this._mode = 0) ; no filtering — let Edit handle everything natively
			return

		; WM_CHAR delivers supplementary-plane characters (e.g. emoji) as two
		; messages: a high surrogate (0xD800-0xDBFF) then a low surrogate
		; (0xDC00-0xDFFF). Buffer the first and combine with the second
		; before running mode-specific filtering/casing.
		if (wParam >= 0xD800 && wParam <= 0xDBFF) {
			this._pendingSurrogate := wParam
			return 0
		}
		if (this._pendingSurrogate) {
			pending := this._pendingSurrogate
			this._pendingSurrogate := 0
			if (wParam >= 0xDC00 && wParam <= 0xDFFF) {
				cp := ((pending - 0xD800) << 10) + (wParam - 0xDC00) + 0x10000
				return this._HandleChar(Chr(cp))
			}
			; stray/unpaired high surrogate — drop it and handle wParam normally
		}

		return this._HandleChar(Chr(wParam))
	}

	; Mode-specific filtering/casing for a single character.
	_HandleChar(ch) {
		code := Ord(ch)

		if (this._mode = 1) {  ; NUMERIC
			isDigit := (code >= 48 && code <= 57)
			isDot := (code = 46)
			if (!isDigit && !isDot)
				return this._RejectInput()

			if (isDot) {
				sel := this._GetSelStartEnd()
				full := this.ctrl.Value
				existing := SubStr(full, 1, sel[1]) . SubStr(full, sel[2] + 1)
				if InStr(existing, ".")
					return this._RejectInput()
			}
			return
		}

		if (this._mode = 2) { ; ALPHA
			if !this._IsAllowedAlphaChar(ch)
				return this._RejectInput()
			return
		}

		if (this._mode = 3 || this._mode = 4) { ; UPPER / LOWER
			transformed := this._TransformChar(ch)
			SendMessage(0x00C2, 1, StrPtr(transformed), this.hwnd) ; EM_REPLACESEL
			return 0
		}

		if (this._mode = 5) { ; SENTENCE
			transformed := this._SentenceCaseChar(ch)
			SendMessage(0x00C2, 1, StrPtr(transformed), this.hwnd)
			return 0
		}

		if (this._mode = 6) { ; TITLE
			transformed := this._TitleCaseChar(ch)
			SendMessage(0x00C2, 1, StrPtr(transformed), this.hwnd)
			return 0
		}
	}

	_OnWMPaste(wParam, lParam, msg, hwnd) {
		; Context-menu paste is caught by the subclass callback (_SubclassProc).
		; This stays as a fallback for any WM_PASTE that arrives via AHK OnMessage.
		if (this._mode = 0)
			return
		return this._DoPaste()
	}

	; -------------------------------------------------------
	; DESTRUCTOR
	; -------------------------------------------------------
	; Removes the window subclass, frees the callback, and removes this
	; instance from the static Instances map. Idempotent — safe to call more
	; than once, and safe to call manually before the GUI closes.
	;
	; `_fromNCDestroy` is for internal use only (see _SubclassProc). When
	; true, this call is happening from inside the subclass callback that's
	; about to be freed, so freeing it immediately would be unsafe. In that
	; case the actual RemoveWindowSubclass/CallbackFree calls are deferred
	; via a zero-delay timer to run after the callback has returned.
	Destroy(_fromNCDestroy := false) {
		if this._destroyed
			return
		this._destroyed := true

		if SuperEdit.Instances.Has(this.hwnd)
			SuperEdit.Instances.Delete(this.hwnd)

		if (this._subclassProc) {
			proc := this._subclassProc
			hwndCopy := this.hwnd
			this._subclassProc := 0

			if _fromNCDestroy {
				SetTimer(() => (
					DllCall("RemoveWindowSubclass", "Ptr", hwndCopy, "Ptr", proc, "UPtr", hwndCopy),
					CallbackFree(proc)
				), -1)
			} else {
				DllCall("RemoveWindowSubclass", "Ptr", hwndCopy, "Ptr", proc, "UPtr", hwndCopy)
				CallbackFree(proc)
			}
		}
	}

	__Delete() {
		this.Destroy()
	}
}
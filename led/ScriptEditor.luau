--!strict

-- Script editor stuff that wraps the Editor stuff.
-- Has basic syntax highlighting & input handling, so yeah.
-- magicoal_nerb

local UserInputService = game:GetService("UserInputService")
local TextService = game:GetService("TextService")
local RunService = game:GetService("RunService")
local Editor = require("./Editor")

export type KeyCommand = (self: ScriptEditor, ctrl: boolean, shift: boolean, alt: boolean) -> boolean

const kRepeatDelay = 0.35
const kRepeatInterval = 0.03
const kGutterWidth = 48
const kZoomStep = 2
const kMinTextSize = 8
const kMaxTextSize = 256

const Theme = {
	MatchHighlight = Color3.fromRGB(234, 92, 0),
	Background = Color3.fromRGB(30, 30, 30),
	Foreground = Color3.fromRGB(212, 212, 212),
	GutterText = Color3.fromRGB(133, 133, 133),
	Selection = Color3.fromRGB(38, 79, 120),
	Caret = Color3.fromRGB(174, 175, 173),
	
	Keyword = "#569CD6",
	String = "#CE9178",
	Number = "#B5CEA8",
	Comment = "#6A9955",
	ActiveLineNum = "#C6C6C6",
}

const ShiftSymbols: { [string]: string } = {
	["1"] = "!", ["2"] = "@", ["3"] = "#", ["4"] = "$", ["5"] = "%",
	["6"] = "^", ["7"] = "&", ["8"] = "*", ["9"] = "(", ["0"] = ")",
	["-"] = "_", ["="] = "+", ["["] = "{", ["]"] = "}", ["\\"] = "|",
	[";"] = ":", ["'"] = '"', [","] = "<", ["."] = ">", ["/"] = "?",
	["`"] = "~",
}

const Keywords: { [string]: boolean } = {
	["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true, ["elseif"] = true, ["end"] = true, ["false"] = true,
	["for"] = true, ["function"] = true, ["if"] = true, ["in"] = true, ["local"] = true, ["nil"] = true, ["not"] = true,
	["or"] = true, ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true, ["until"] = true, ["while"] = true,
	["print"] = true, ["workspace"] = true, ["require"] = true, ["self"] = true, ["export"] = true, ["type"] = true, ["setmetatable"] = true,
	["getfenv"] = true, ["newproxy"] = true, ["rawget"] = true, ["rawset"] = true, ["continue"] = true, ["getmetatable"] = true,
	["CFrame"] = true, ["Vector3"] = true, ["Color3"] = true, ["const"] = true, ["table"] = true, ["math"] = true, ["game"] = true,
	["string"] = true,
}

export type ScriptEditor = {
	src: Editor.Editor,
	textLabel: TextLabel,
	lineNumbers: TextLabel,
	caretLabel: TextLabel,
	highlightFolder: Folder,
	highlightPool: { Frame },

	boundsParams: GetTextBoundsParams,
	defaultTextSize: number,
	charWidth: number,

	dragging: boolean,
	clipboard: string,
	heldKey: Enum.KeyCode?,
	heldTime: number,
	capsLock: boolean,
	nextRepeatTime: number,

	matchPool: { Frame },
	matches: { Editor.MatchResult },
	searchQuery: string,
	activeModal: ("find" | "goto")?,
	modalEditor: Editor.Editor,
	modalPlaceholder: string,
	modalFrame: Frame,
	modalInputLabel: TextLabel,
	modalCaret: Frame,
	modalStatus: TextLabel,
	
	lastClickTime: number,
	lastClickPos: number,
	
	connections: { RBXScriptConnection },
}

local ScriptEditor = {}

-- Creating stuff
local function e(kind: string, props: { [string]: any }, children: { [string]: Instance }?): any
	local inst = Instance.new(kind)
	for key, value in props do
		if key ~= "Parent" then
			(inst :: any)[key] = value
		end
	end

	if children then
		for name, child in children do
			child.Name = name
			child.Parent = inst
		end
	end

	if props.Parent then
		inst.Parent = props.Parent
	end

	return inst
end

-- Chord helpers
local function isCtrlDown(): boolean
	return UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
end

local function isShiftDown(): boolean
	return UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)
end

local function isAltDown(): boolean
	return UserInputService:IsKeyDown(Enum.KeyCode.LeftAlt)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightAlt)
end

-- Get a printable character from it (english rn, sorry!)
local function resolvePrintableChar(keyCode: Enum.KeyCode, shift: boolean): string?
	if keyCode == Enum.KeyCode.Space then
		return " "
	end

	if keyCode.Value < 32 or keyCode.Value > 126 then
		return nil
	end

	local str = UserInputService:GetStringForKeyCode(keyCode)
	if #str == 0 then
		str = string.char(keyCode.Value)
	end

	if shift then
		if ShiftSymbols[str] then
			return ShiftSymbols[str]
		end
		return string.upper(str)
	else
		return string.lower(str)
	end
end

local function escapeRichText(s: string): string
	return (s:gsub("&", "&amp;")
		:gsub("<", "&lt;")
		:gsub(">", "&gt;")
		:gsub('"', "&quot;")
		:gsub("'", "&apos;"))
end

local function highlight(src: string): string
	local spans: { string } = {}
	local put = function(c: string, s: string): string
		table.insert(spans, `<font color="{c}">{escapeRichText(s)}</font>`)
		return `\1{#spans}\2`
	end

	-- make it so u cant escape richtext
	src = src:gsub("[\1\2]", "")

	-- multiline comments & strings
	src = src:gsub("%-%-%[(=*)%[.-%]%1%]", function(c) return put(Theme.Comment, c) end)
	src = src:gsub("%[(=*)%[.-%]%1%]", function(s) return put(Theme.String, s) end)
	src = src:gsub("%-%-[^\n]*", function(c) return put(Theme.Comment, c) end)

	-- single-line strings and comments
	src = src:gsub('("[^\n"]*")', function(s) return put(Theme.String, s) end)
	src = src:gsub("('[^\n']*')", function(s) return put(Theme.String, s) end)
	src = src:gsub("(`[^\n`]*`)", function(s) return put(Theme.String, s) end)

	-- escape leftover raw text after strings/comments so quotes don't break escapes
	src = src:gsub("([^\1\2]+)", escapeRichText)

	-- attributes (@native, @checked, etc.)
	src = src:gsub("(@[%a_][%w_]*)", function(a) return put(Theme.Keyword, a) end)

	-- hex family (this one takes use of the [set] pattern in lua)
	src = " " .. src
	src = src:gsub("([^\1%w_])(0[xX][%da-fA-F_]+)%f[^%w_]", function(p, n) return p .. put(Theme.Number, n) end)
	src = src:gsub("([^\1%w_])(0[bB][01_]+)%f[^%w_]", function(p, n) return p .. put(Theme.Number, n) end)

	-- decimal family (matches stuff w/ _'s aswell)
	src = src:gsub("([^\1%w_])(%d[%d_]*%.?[%d_]*)%f[^%w_]", function(p, n) return p .. put(Theme.Number, n) end)
	src = string.sub(src, 2)

	-- check for keywords (they are alphabetical or an underscore, followed by alphanumeric [or an underscore])
	src = src:gsub("[%a_][%w_]*", function(w) return if Keywords[w] then put(Theme.Keyword, w) else w end)
	return (src:gsub("\1(%d+)\2", function(i) return spans[tonumber(i) :: number] end))
end

-- Self explanatory
local function getCurrentLineWithNewline(self: ScriptEditor): string
	local src = self.src
	local lineStart = Editor.getStartLine(src, src.head)
	local lineEnd = Editor.getStartEnd(src, src.head)
	if lineEnd < src.totalLength then
		lineEnd += 1
	end

	return Editor.slice(src, lineStart, lineEnd)
end

-- We jump to whatever match we found
local function jumpToMatch(self: ScriptEditor, index: number)
	local match = self.matches[index]
	if not match then
		return
	end

	Editor.moveTo(self.src, match.start, false)
	Editor.moveTo(self.src, match.finish, true)
	
	self.modalStatus.Text = `{index}/{#self.matches}`
	ScriptEditor.render(self)
end

-- Step where we want to given the match array
local function stepFind(self: ScriptEditor, backwards: boolean)
	local count = #self.matches
	if count == 0 then
		self.modalStatus.Text = "0/0"
		return
	end

	local curLow = math.min(self.src.anchor, self.src.head)
	if backwards then
		for i = count, 1, -1 do
			if self.matches[i].start < curLow then
				jumpToMatch(self, i)
				return
			end
		end
		
		-- Wrap to last
		jumpToMatch(self, count)
	else
		for i = 1, count do
			if self.matches[i].start > curLow then
				jumpToMatch(self, i)
				return
			end
		end
		
		-- Wrap to first
		jumpToMatch(self, 1)
	end
end

function ScriptEditor.renderMatches(self: ScriptEditor, lineHeight: number)
	local pool = self.matchPool
	local matches = self.matches

	if #matches == 0 then
		-- Hmm... nothing then
		for i = 1, #pool do
			pool[i].Visible = false
		end
		
		return
	end
	
	local src = self.src
	local firstVisibleLine = src.canvasPosition
	local lastVisibleLine = firstVisibleLine + src.canvasLines - 1
	local poolIdx = 0

	for _, match in matches do
		if match.line < firstVisibleLine then
			-- Well, we can't see this since it's before what we can see
			continue
		elseif match.line > lastVisibleLine then
			-- Well, we can't see this since it's after what we can see
			break
		end

		local lineStart = Editor.getLineStart(src, match.line)
		local startCol = match.start - lineStart
		local endCol = match.finish - lineStart
		poolIdx += 1
		
		local frame = pool[poolIdx]
		if not frame then
			-- Create a frame!!
			frame = e("Frame", {
				BorderSizePixel = 0,
				BackgroundColor3 = Theme.MatchHighlight,
				BackgroundTransparency = 0.55,
				ZIndex = math.max(0, self.textLabel.ZIndex - 2),
				Parent = self.highlightFolder,
			})
			
			pool[poolIdx] = frame
		end

		frame.Position = UDim2.fromOffset(startCol * self.charWidth, (match.line - firstVisibleLine) * lineHeight)
		frame.Size = UDim2.fromOffset((endCol - startCol) * self.charWidth, lineHeight)
		frame.Visible = true
	end

	for i = poolIdx + 1, #pool do
		pool[i].Visible = false
	end
end

function ScriptEditor.renderSelections(self: ScriptEditor, lineHeight: number)
	local rects = Editor.getSelectionRects(self.src, self.charWidth, lineHeight)
	local pool = self.highlightPool

	-- Create the visual, create a frame if needed for the pool
	for i, rect in rects do
		local frame = pool[i]
		if not frame then
			frame = e("Frame", {
				BorderSizePixel = 0,
				BackgroundColor3 = Theme.Selection,
				BackgroundTransparency = 0.25,
				ZIndex = math.max(0, self.textLabel.ZIndex - 1),
				Parent = self.highlightFolder,
			})
			
			pool[i] = frame
		end

		frame.Position = UDim2.fromOffset(rect.x, rect.y)
		frame.Size = UDim2.fromOffset(rect.width, rect.height)
		frame.Visible = true
	end

	-- And cleanup the unused ones
	for i = #rects + 1, #pool do
		pool[i].Visible = false
	end
end

function ScriptEditor.renderLineNumbers(self: ScriptEditor)
	local src = self.src
	local currentLine = Editor.getLineOf(src, src.head)
	local totalLines = math.max(1, Editor.getLineOf(src, src.totalLength))
	local firstLine = src.canvasPosition
	local lastLine = math.min(totalLines, firstLine + src.canvasLines - 1)

	-- Go through the visible lines
	local lines = table.create(lastLine - firstLine + 1) :: { string }
	for ln = firstLine, lastLine do
		if ln == currentLine then
			table.insert(lines, `<font color="{Theme.ActiveLineNum}"><b>{ln}</b></font>`)
		else
			table.insert(lines, tostring(ln))
		end
	end

	self.lineNumbers.Text = table.concat(lines, "\n")
end

function ScriptEditor.render(self: ScriptEditor)
	-- Rerender the text and such
	local textLabel = self.textLabel
	local src = self.src
	local lineHeight = textLabel.TextSize * textLabel.LineHeight
	local caret = Editor.getCaretPosition(src, self.charWidth, lineHeight)

	textLabel.Text = highlight(Editor.getRenderText(src))
	self.caretLabel.Position = UDim2.fromOffset(caret.X, caret.Y)
	src.canvasLines = textLabel.AbsoluteSize.Y // textLabel.TextSize

	ScriptEditor.renderSelections(self, lineHeight)
	ScriptEditor.renderLineNumbers(self)
end

function ScriptEditor.setFontSize(self: ScriptEditor, newSize: number)
	-- Rerender the sizes
	local clamped = math.clamp(newSize, kMinTextSize, kMaxTextSize)
	self.textLabel.TextSize = clamped
	self.caretLabel.TextSize = clamped
	self.lineNumbers.TextSize = clamped

	self.boundsParams.Size = clamped
	self.charWidth = TextService:GetTextBoundsAsync(self.boundsParams).X / 100

	ScriptEditor.render(self)
end

function ScriptEditor.setSource(self: ScriptEditor, source: string)
	-- Sets the new source yay
	self.src = Editor.new(source)
	ScriptEditor.render(self)
end

function ScriptEditor.getSource(self: ScriptEditor): string
	-- Gets the content of what we have
	return Editor.slice(self.src, 0, self.src.totalLength)
end

local function renderModal(self: ScriptEditor)
	if not self.activeModal then
		return
	end

	local modalEditor = self.modalEditor
	if modalEditor.totalLength == 0 then
		-- Well it's empty lol
		self.modalInputLabel.TextColor3 = Theme.GutterText
		self.modalInputLabel.Text = self.modalPlaceholder
		self.modalCaret.Position = UDim2.fromOffset(0, 6)
	else
		-- Then we need to make it fit properly
		self.modalInputLabel.TextColor3 = Theme.Foreground
		self.modalInputLabel.Text = Editor.getRenderText(modalEditor)

		-- Up to bound params lol
		local oldSize = self.boundsParams.Size
		self.boundsParams.Size = self.modalInputLabel.TextSize
		self.boundsParams.Text = Editor.slice(modalEditor, 0, modalEditor.head)
		
		local caretX = if modalEditor.head > 0 then TextService:GetTextBoundsAsync(self.boundsParams).X else 0
		self.boundsParams.Size = oldSize
		self.boundsParams.Text = string.rep("m", 100)

		self.modalCaret.Position = UDim2.fromOffset(caretX, 6)
	end
end

local function closeModal(self: ScriptEditor)
	-- Close the modal
	self.activeModal = nil
	self.modalFrame.Visible = false
	table.clear(self.matches)
	ScriptEditor.render(self)
end

local function updateLiveSearch(self: ScriptEditor)
	self.searchQuery = Editor.slice(self.modalEditor, 0, self.modalEditor.totalLength)
	self.matches = Editor.match(self.src, self.searchQuery, false)

	-- Base cases
	local count = #self.matches
	if count == 0 then
		self.modalStatus.Text = if #self.searchQuery > 0 then "0/0" else ""
		return
	end

	-- Look at our smallest selection rn
	local curLow = math.min(self.src.anchor, self.src.head)
	local targetIdx = 1
	for i, match in self.matches do
		if match.start >= curLow then
			-- First match we can select
			targetIdx = i
			break
		end
	end

	jumpToMatch(self, targetIdx)
end

-- Opens up that menu on the top right which helps with find and goto
local function openModal(self: ScriptEditor, mode: "find" | "goto")
	self.activeModal = mode
	self.modalFrame.Visible = true

	if mode == "find" then
		local sel = Editor.getSelection(self.src)
		if #sel > 0 and not string.find(sel, "\n", 1, true) then
			self.searchQuery = sel
		end
		
		self.modalPlaceholder = "Find (Lua pattern... ooo)"
		self.modalEditor = Editor.new(self.searchQuery)
		
		Editor.moveTo(self.modalEditor, 0, false)
		Editor.moveTo(self.modalEditor, self.modalEditor.totalLength, true)
		updateLiveSearch(self)
	else
		table.clear(self.matches)
		
		local curLine = Editor.getLineOf(self.src, self.src.head)
		local maxLine = math.max(1, Editor.getLineOf(self.src, self.src.totalLength))
		self.modalPlaceholder = `Go to line (1-{maxLine})...`
		self.modalEditor = Editor.new(tostring(curLine))
		
		Editor.moveTo(self.modalEditor, 0, false)
		Editor.moveTo(self.modalEditor, self.modalEditor.totalLength, true)
		self.modalStatus.Text = `/{maxLine}`
	end

	renderModal(self)
	ScriptEditor.render(self)
end

const CtrlCommands: { [Enum.KeyCode]: KeyCommand } = {
	[Enum.KeyCode.C] = function(self)
		local sel = Editor.getSelection(self.src)
		self.clipboard = if #sel > 0 then sel else getCurrentLineWithNewline(self)
		return false
	end,

	[Enum.KeyCode.X] = function(self)
		local src = self.src
		local low, high = math.min(src.anchor, src.head), math.max(src.anchor, src.head)

		if low ~= high then
			self.clipboard = Editor.slice(src, low, high)
			Editor.replace(src, low, high, "")
		else
			self.clipboard = getCurrentLineWithNewline(self)
			Editor.deleteLine(src)
		end

		return true
	end,

	[Enum.KeyCode.V] = function(self)
		if #self.clipboard > 0 then
			Editor.insert(self.src, self.clipboard)
		end
		return true
	end,

	[Enum.KeyCode.Z] = function(self, _, shift)
		if shift then
			Editor.redo(self.src)
		else
			Editor.undo(self.src)
		end
		return true
	end,

	[Enum.KeyCode.Y] = function(self)
		Editor.redo(self.src)
		return true
	end,

	[Enum.KeyCode.A] = function(self)
		Editor.moveTo(self.src, 0, false)
		Editor.moveTo(self.src, self.src.totalLength, true)
		return false
	end,

	[Enum.KeyCode.K] = function(self, _, shift)
		if not shift then
			return false
		end
		Editor.deleteLine(self.src)
		return true
	end,

	[Enum.KeyCode.Slash] = function(self)
		Editor.comment(self.src)
		return true
	end,

	[Enum.KeyCode.F] = function(self)
		openModal(self, "find")
		return false
	end,

	[Enum.KeyCode.G] = function(self)
		openModal(self, "goto")
		return false
	end,

	[Enum.KeyCode.Minus] = function(self)
		ScriptEditor.setFontSize(self, self.textLabel.TextSize - kZoomStep)
		return true
	end,

	[Enum.KeyCode.Equals] = function(self)
		ScriptEditor.setFontSize(self, self.textLabel.TextSize + kZoomStep)
		return true
	end,

	[Enum.KeyCode.Zero] = function(self)
		ScriptEditor.setFontSize(self, self.defaultTextSize)
		return true
	end,
}

const NavCommands: { [Enum.KeyCode]: KeyCommand } = {
	[Enum.KeyCode.Backspace] = function(self, ctrl)
		Editor.backspace(self.src, ctrl)
		return true
	end,

	[Enum.KeyCode.Delete] = function(self, ctrl)
		local src = self.src
		if src.anchor ~= src.head then
			Editor.backspace(src, false)
		elseif src.head < src.totalLength then
			Editor.moveHorizontal(src, 1, false, ctrl)
			Editor.backspace(src, ctrl)
		end
		return true
	end,

	[Enum.KeyCode.Up] = function(self, _, shift, alt)
		Editor.moveVertical(self.src, -1, shift, alt)
		return true
	end,

	[Enum.KeyCode.Down] = function(self, _, shift, alt)
		Editor.moveVertical(self.src, 1, shift, alt)
		return true
	end,

	[Enum.KeyCode.Left] = function(self, ctrl, shift)
		Editor.moveHorizontal(self.src, -1, shift, ctrl)
		return true
	end,

	[Enum.KeyCode.Right] = function(self, ctrl, shift)
		Editor.moveHorizontal(self.src, 1, shift, ctrl)
		return true
	end,

	[Enum.KeyCode.Return] = function(self)
		Editor.insert(self.src, "\n")
		return true
	end,

	[Enum.KeyCode.Tab] = function(self, _, shift)
		Editor.tab(self.src, shift)
		return true
	end,
}

local function handleModalKey(self: ScriptEditor, keyCode: Enum.KeyCode, ctrl: boolean, shift: boolean, alt: boolean): boolean
	local modalEditor = self.modalEditor

	if keyCode == Enum.KeyCode.Escape then
		closeModal(self)
		return false
	elseif keyCode == Enum.KeyCode.Return then
		if self.activeModal == "goto" then
			local text = Editor.slice(modalEditor, 0, modalEditor.totalLength)
			local lineStr, colStr = string.match(text, "^(%d+):?(%d*)$")
			
			local targetLine = if lineStr then tonumber(lineStr) else nil
			local targetCol = if colStr and #colStr > 0 then math.max(0, (tonumber(colStr) :: number) - 1) else nil
			if targetLine then
				Editor.gotoLine(self.src, targetLine, targetCol)
			end
			
			closeModal(self)
		else
			stepFind(self, shift)
		end
		return false
	elseif keyCode == Enum.KeyCode.F3 then
		stepFind(self, shift)
		return false
	end

	-- Reuse single-line actions lol
	local mutated = false
	local repeatable = false

	if ctrl then
		if keyCode == Enum.KeyCode.A then
			Editor.moveTo(modalEditor, 0, false)
			Editor.moveTo(modalEditor, modalEditor.totalLength, true)
		elseif keyCode == Enum.KeyCode.C then
			self.clipboard = Editor.getSelection(modalEditor)
		elseif keyCode == Enum.KeyCode.X then
			local low, high = math.min(modalEditor.anchor, modalEditor.head), math.max(modalEditor.anchor, modalEditor.head)
			
			if low ~= high then
				self.clipboard = Editor.slice(modalEditor, low, high)
				Editor.replace(modalEditor, low, high, "")
				mutated = true
			end
		elseif keyCode == Enum.KeyCode.V and #self.clipboard > 0 then
			local clean = string.gsub(self.clipboard, "\n", "")
			Editor.insert(modalEditor, clean)
			mutated = true
			repeatable = true
		elseif keyCode == Enum.KeyCode.Z then
			if shift then Editor.redo(modalEditor) else Editor.undo(modalEditor) end
			mutated = true
			repeatable = true
		elseif keyCode == Enum.KeyCode.F then
			openModal(self, "find")
			return false
		elseif keyCode == Enum.KeyCode.G then
			openModal(self, "goto")
			return false
		end
	elseif keyCode == Enum.KeyCode.Backspace then
		Editor.backspace(modalEditor, ctrl)
		mutated = true
		repeatable = true
	elseif keyCode == Enum.KeyCode.Delete then
		if modalEditor.anchor ~= modalEditor.head then
			Editor.backspace(modalEditor, false)
		elseif modalEditor.head < modalEditor.totalLength then
			Editor.moveHorizontal(modalEditor, 1, false, ctrl)
			Editor.backspace(modalEditor, ctrl)
		end
		mutated = true
		repeatable = true
	elseif keyCode == Enum.KeyCode.Left then
		Editor.moveHorizontal(modalEditor, -1, shift, ctrl)
		repeatable = true
	elseif keyCode == Enum.KeyCode.Right then
		Editor.moveHorizontal(modalEditor, 1, shift, ctrl)
		repeatable = true
	elseif not ctrl and not alt then
		local char = resolvePrintableChar(keyCode, shift or self.capsLock)
		if char then
			Editor.insert(modalEditor, char)
			mutated = true
			repeatable = true
		end
	end

	if mutated and self.activeModal == "find" then
		updateLiveSearch(self)
	end

	renderModal(self)
	ScriptEditor.render(self)
	return repeatable
end

function ScriptEditor.handleKey(self: ScriptEditor, keyCode: Enum.KeyCode, ctrl: boolean, shift: boolean, alt: boolean): boolean
	if self.activeModal then
		return handleModalKey(self, keyCode, ctrl, shift, alt)
	end
	
	if keyCode == Enum.KeyCode.CapsLock then
		self.capsLock = not self.capsLock
		return false
	end
	
	-- Find a command
	local cmd = if ctrl then CtrlCommands[keyCode] else NavCommands[keyCode]
	if cmd then
		local repeatable = cmd(self, ctrl, shift, alt)
		ScriptEditor.render(self)
		
		return repeatable
	end
	
	-- Base keycodes then
	local navWithMods = NavCommands[keyCode]
	if navWithMods then
		local repeatable = navWithMods(self, ctrl, shift, alt)
		ScriptEditor.render(self)
		
		return repeatable
	end
	
	-- Then it's just a character
	if not ctrl and not alt then
		local char = resolvePrintableChar(keyCode, shift or self.capsLock)
		if char then
			Editor.insert(self.src, char)
			ScriptEditor.render(self)
			return true
		end
	end

	return false
end

function ScriptEditor.heartbeat(self: ScriptEditor, dt: number)
	self.caretLabel.Visible = (os.clock() * 2.0) % 1.0 < 0.5

	local heldKey = self.heldKey
	if heldKey then
		if not UserInputService:IsKeyDown(heldKey) then
			self.heldKey = nil
			return
		end

		self.heldTime += dt
		if self.heldTime >= self.nextRepeatTime then
			self.nextRepeatTime += kRepeatInterval
			ScriptEditor.handleKey(self, heldKey, isCtrlDown(), isShiftDown(), isAltDown())
		end
	end
end

function ScriptEditor.new(textLabel: TextLabel, source: string?): ScriptEditor
	local lineNumbers = textLabel:WaitForChild("LineNumber") :: TextLabel
	local caretLabel = textLabel:WaitForChild("Caret") :: TextLabel
	textLabel.BackgroundColor3 = Theme.Background
	textLabel.TextColor3 = Theme.Foreground
	caretLabel.TextColor3 = Theme.Caret
	lineNumbers.BackgroundColor3 = Theme.Background
	lineNumbers.TextColor3 = Theme.GutterText

	local highlightFolder: Folder = e("Folder", {
		Name = "SelectionHighlights",
		Parent = textLabel,
	})

	local modalCaret: Frame = e("Frame", {
		Name = "Caret",
		Size = UDim2.fromOffset(1, 16),
		BackgroundColor3 = Theme.Caret,
		BorderSizePixel = 0,
		ZIndex = textLabel.ZIndex + 7,
	})

	local modalInputLabel: TextLabel = e("TextLabel", {
		Name = "Input",
		Position = UDim2.fromOffset(8, 2),
		Size = UDim2.new(1, -84, 1, -4),
		BackgroundTransparency = 1,
		TextColor3 = Theme.Foreground,
		FontFace = textLabel.FontFace,
		TextSize = 14,
		TextXAlignment = Enum.TextXAlignment.Left,
		ClipsDescendants = true,
		ZIndex = textLabel.ZIndex + 6,
	}, {
		Caret = modalCaret,
	})

	local modalStatus: TextLabel = e("TextLabel", {
		Name = "Status",
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, -8, 0, 2),
		Size = UDim2.new(0, 72, 1, -4),
		BackgroundTransparency = 1,
		TextColor3 = Theme.GutterText,
		FontFace = textLabel.FontFace,
		TextSize = 13,
		TextXAlignment = Enum.TextXAlignment.Right,
		ZIndex = textLabel.ZIndex + 6,
	})

	local modalFrame: Frame = e("Frame", {
		Name = "SearchModal",
		AnchorPoint = Vector2.new(1, 0),
		BorderSizePixel = 0,
		Position = UDim2.new(1, -12, 0, 8),
		Size = UDim2.fromOffset(280, 32),
		BackgroundColor3 = Color3.fromRGB(37, 37, 38),
		BorderColor3 = Color3.fromRGB(69, 69, 69),
		ZIndex = textLabel.ZIndex + 5,
		Visible = false,
		Parent = textLabel,
	}, {
		Input = modalInputLabel,
		Status = modalStatus,
	})

	-- just something man
	local params = Instance.new("GetTextBoundsParams")
	params.Text = string.rep("m", 100)
	params.Width = math.huge
	params.Font = textLabel.FontFace
	params.Size = textLabel.TextSize

	local charWidth = TextService:GetTextBoundsAsync(params).X / 100

	local self: ScriptEditor = {
		src = Editor.new(source or ""),
		textLabel = textLabel,
		lineNumbers = lineNumbers,
		caretLabel = caretLabel,
		highlightFolder = highlightFolder,
		highlightPool = {},
		matchPool = {},

		matches = {},
		searchQuery = "",
		activeModal = nil,
		modalEditor = Editor.new(""),
		modalPlaceholder = "",
		modalFrame = modalFrame,
		modalInputLabel = modalInputLabel,
		modalCaret = modalCaret,
		modalStatus = modalStatus,

		boundsParams = params,
		defaultTextSize = textLabel.TextSize,
		charWidth = charWidth,

		dragging = false,
		clipboard = "",
		heldKey = nil,
		heldTime = 0,
		capsLock = false,
		nextRepeatTime = 0,

		connections = {},

		lastClickTime = 0.0,
		lastClickPos = 0,
	}

	-- sorry for the crust lol
	-- lwky making your own ui system for this is a pain
	-- in the ass to do

	table.insert(self.connections, UserInputService.InputChanged:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseWheel then
			local src = self.src
			local maxLines = math.max(1, Editor.getLineOf(src, src.totalLength))
			src.canvasPosition = math.clamp(src.canvasPosition - input.Position.Z, 1, maxLines)
			ScriptEditor.render(self)
		elseif self.dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
			local position = Vector2.new(input.Position.X, input.Position.Y) - self.textLabel.AbsolutePosition
			local lineHeight = self.textLabel.TextSize * self.textLabel.LineHeight
			local id = Editor.getPositionFromCursor(self.src, self.charWidth, position.X, position.Y, lineHeight)

			Editor.moveTo(self.src, id, true)
			ScriptEditor.render(self)
		end
	end))

	table.insert(self.connections, UserInputService.InputEnded:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			self.dragging = false
		elseif input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode == self.heldKey then
			self.heldKey = nil
		end
	end))

	table.insert(self.connections, UserInputService.InputBegan:Connect(function(input: InputObject, _gameProcessed: boolean)
		if input.UserInputType == Enum.UserInputType.Keyboard then
			local repeatable = ScriptEditor.handleKey(self, input.KeyCode, isCtrlDown(), isShiftDown(), isAltDown())
			if repeatable then
				self.heldKey = input.KeyCode
				self.heldTime = 0
				self.nextRepeatTime = kRepeatDelay
			end
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 then
			if self.activeModal then
				closeModal(self)
			end

			local position = Vector2.new(input.Position.X, input.Position.Y) - self.textLabel.AbsolutePosition
			local lineHeight = self.textLabel.TextSize * self.textLabel.LineHeight
			local id = Editor.getPositionFromCursor(self.src, self.charWidth, position.X, position.Y, lineHeight)

			local now = os.clock()
			local isDoubleClick = (now - self.lastClickTime <= 0.35) and (math.abs(id - self.lastClickPos) <= 1)
			self.lastClickTime = now
			self.lastClickPos = id

			if isDoubleClick then
				-- Bang select word
				self.dragging = false
				local wordLow, wordHigh = Editor.getWordBounds(self.src, id)
				Editor.moveTo(self.src, wordLow, false)
				Editor.moveTo(self.src, wordHigh, true)
			else
				-- Nah we dont
				self.dragging = true
				Editor.moveTo(self.src, id, isShiftDown())
			end

			ScriptEditor.render(self)
		end
	end))

	table.insert(self.connections, RunService.Heartbeat:Connect(function(dt: number)
		ScriptEditor.heartbeat(self, dt)
	end))

	ScriptEditor.render(self)
	return self
end

function ScriptEditor.destroy(self: ScriptEditor)
	for _, conn in self.connections do
		conn:Disconnect()
	end

	table.clear(self.connections)
	self.highlightFolder:Destroy()
end

return ScriptEditor

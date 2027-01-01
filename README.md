# led
lua editor ok. doesn't rlly need to be but was made for a friend

## features
- gap buffer system to reduce insertion/deletion overhead cost (was the least friction to implement compared to a piece tree)
- double click to select word
- undo/redo
- copy/paste
- cut
- zoom
- find
- goto
- move lines (alt)
- selection
- syntax highlighting
- ctrl hotkeys and such i guess
- does not use textboxes so we dont have the same limitations
- text based lol

## screenshots
<img width="1169" height="1073" alt="image" src="https://github.com/user-attachments/assets/c97736cd-4fe3-405e-8f24-8d480c7c0d83" />

## usage
```luau
require("./ScriptEditor").new(
	script.Parent:WaitForChild("TextLabel"),
	require("./Source")
)
```

## explorer setup
<img width="266" height="194" alt="image" src="https://github.com/user-attachments/assets/f901ddf0-e209-472b-9e3c-0c187f69e376" />

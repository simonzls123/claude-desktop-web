' Start the Claude Desktop Web relay tunnel supervisor hidden (log: relay.log)
Set fso = CreateObject("Scripting.FileSystemObject")
base = fso.GetParentFolderName(WScript.ScriptFullName)
Set sh = CreateObject("WScript.Shell")
sh.CurrentDirectory = base
cmd = "cmd /c py -3.14 -u """ & base & "\supervisor.py"" >> """ & base & "\relay.log"" 2>&1"
sh.Run cmd, 0, False

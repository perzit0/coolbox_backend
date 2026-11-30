' COOLBOX - Ejecuta la copia de comprobantes sin mostrar ninguna ventana.
Dim carpeta
carpeta = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
CreateObject("WScript.Shell").Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & carpeta & "\respaldo_comprobantes.ps1""", 0, False

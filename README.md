# Mini-Race

Mini-Rennen ist ein Rennspiel für Windows, das komplett in **einer einzigen `.bat`-Datei** steckt.
Man braucht keine Installation, keine Adminrechte und keine weiteren Downloads: Doppelklick, und das Rennen läuft.

<p>
  <img src="screenshots/weihnachtsdorf.png" width="49%" alt="Strecke Weihnachtsdorf">
  <img src="screenshots/monaco.png" width="49%" alt="Strecke Circuit de Monaco">
</p>
<p>
  <img src="screenshots/nuerburgring.png" width="49%" alt="Strecke Nürburgring GP">
  <img src="screenshots/waldkurs.png" width="49%" alt="Strecke Waldkurs">
</p>

## Funktionen

- **Vier Strecken:**
  - Waldkurs
  - Nürburgring GP
  - Circuit de Monaco mit Hafen und Stadt
  - Weihnachtsdorf im Schnee, dort fahren alle mit Rentierschlitten. Mit dieser Strecke startet das Spiel.
- **Drei KI-Gegner** in drei Stufen (Leicht, Normal, Schwer). Ein Rennen geht über 3, 5 oder 10 Runden.
- **Mehrspieler** über einen gemeinsamen Ordner, ganz ohne Server:
  1. Einer wählt *Rechtsklick → Mehrspieler → Rennen ausschreiben*.
  2. Alle anderen drücken innerhalb von 15 Sekunden **M** und fahren mit.
- **Rundenzeiten und Bestzeit** im Spiel. Jedes Ergebnis wird in der Logdatei `Rennen_Log.csv` gespeichert.
- **Fahrschule (F1):** ein interaktives Tutorial mit 11 Schritten, vom ersten Gasgeben bis zum Mehrspieler-Rennen. Man kann es jederzeit starten und wieder beenden.

<img src="screenshots/fahrschule.png" width="60%" alt="Fahrschule">

## Steuerung

| Taste | Funktion |
|---|---|
| `↑` / `W` | Gas |
| `↓` / `S` | Bremsen, im Stand rückwärts |
| `←` `→` / `A` `D` | Lenken |
| `P` | Pause |
| `R` | Neues Rennen |
| `Leertaste` | Nach dem Zieleinlauf: neues Rennen |
| `M` | Bei einem ausgeschriebenen Mehrspieler-Rennen mitfahren |
| `F1` | Fahrschule starten oder beenden |
| `Esc` | Beenden |
| Rechtsklick | Menü: Strecke, Mehrspieler, Schwierigkeit, Runden |
| Obere Leiste ziehen | Fenster verschieben |

In der Fahrschule geht es mit `Enter` weiter, die `Rücktaste` springt einen Schritt zurück. `R` setzt das Auto an den Start, und `Esc` oder `F1` beendet die Fahrschule.

## Voraussetzungen

- Windows 10 oder Windows 11
- Windows PowerShell 5.1 und .NET Framework 4.x. Beides ist bei Windows schon dabei.

## Starten

1. [`Mini-Rennen.bat`](Mini-Rennen.bat) öffnen und *Download raw file* wählen. Alternativ das ganze Repository über *Code → Download ZIP* laden.
2. Die Datei doppelklicken.
   - Beim Start wird der Spielcode kurz kompiliert, deshalb dauert es einen Moment, bis das Fenster erscheint.
   - Meldet Windows *„Der Computer wurde durch Windows geschützt“*, klickt man auf *Weitere Informationen → Trotzdem ausführen*.

## Einstellungen

Ganz oben in `Mini-Rennen.bat` stehen zwei Einstellungen, die man mit einem Texteditor ändern kann:

```powershell
$status   = ''                    # gemeinsamer Ordner, leer = nur dieser PC
$meinName = $env:USERNAME         # Name in Mehrspieler und Logdatei
```

| Variable | Bedeutung |
|---|---|
| `$status` | Gemeinsamer Ordner für Mehrspieler und Logdatei. Ist er leer, bleibt alles auf diesem PC in `%APPDATA%\MiniRennen`. |
| `$meinName` | Name, der im Mehrspieler und in der Logdatei erscheint. Standard ist der Windows-Benutzername. |

### Mehrspieler über mehrere PCs

Alle Mitspieler tragen in `$status` denselben Ordner ein, zum Beispiel eine Netzwerkfreigabe:

```powershell
$status = '\\server\freigabe\Spiele'
```

Dabei gilt:

- **Rechte:** Alle brauchen in diesem Ordner Lese- und Schreibrechte.
- **Uhrzeit:** Der Rennstart richtet sich nach der Systemuhr, deshalb sollten alle Rechner die gleiche Uhrzeit haben. Im Firmennetz passiert das normalerweise automatisch.
- **Ohne Eintrag:** Bleibt `$status` leer, funktioniert Mehrspieler nur zwischen mehreren Fenstern auf demselben PC. Zum Ausprobieren reicht das.

### Was im Ordner gespeichert wird

| Datei / Ordner | Inhalt |
|---|---|
| `Rennen_Log.csv` | Alle Rennergebnisse: Datum, Strecke, Einzel/Mehrspieler, Name, Platz, Gesamtzeit, beste Runde |
| `Rennen\` | Austauschdateien für den Mehrspieler-Modus |

Ist ein eingetragener Ordner nicht erreichbar, funktionieren Einzelrennen und Fahrschule trotzdem.

## Wie es funktioniert

Die Datei ist ein **Batch/PowerShell-Hybrid**:

```bat
<# :
@echo off
set "SELF=%~f0"
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "Invoke-Expression ([IO.File]::ReadAllText($env:SELF))"
exit /b
#>
```

1. `cmd.exe` führt nur die ersten Zeilen aus. Sie starten PowerShell unsichtbar mit derselben Datei.
2. Für PowerShell ist der Block `<# … #>` ein Kommentar. Darunter folgt das eigentliche Spiel.
3. Das Spiel ist C#-Code (Windows Forms und GDI+), den `Add-Type` beim Start im Speicher kompiliert.

Im Mehrspieler schreibt jeder Spieler seine Position alle 25 ms in eine eigene Datei im gemeinsamen Ordner und liest die Dateien der anderen.

## Probleme?

- **„Das Spiel konnte nicht gestartet werden“:** Meist ist die Datei beschädigt, z. B. beim Kopieren nicht vollständig übernommen. Die Meldung zeigt den genauen Fehler.
- **Mehrspieler findet niemanden:** Prüfen, ob alle denselben `$status`-Ordner eingetragen haben und dort schreiben dürfen.
- **Zeilenenden:** `Mini-Rennen.bat` braucht Windows-Zeilenenden (CRLF). Die `.gitattributes` im Repository sorgt dafür, dass Git sie nicht umwandelt.

## Siehe auch

[Mini-Rider](https://github.com/LOXZ/Mini-Rider): ein Physik-Fahrradspiel mit Strecken-Editor, ebenfalls in einer einzigen `.bat`-Datei.

## Lizenz

[GNU General Public License v3.0](LICENSE)

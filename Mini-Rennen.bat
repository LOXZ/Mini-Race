<# :
@echo off
rem ==========================================
rem  Mini-Rennen - Rennspiel als Widget (960 x 540)
rem  Steuerung: Pfeiltasten oder WASD
rem  P = Pause, R = Neustart, M = Mitfahren, Esc = Beenden
rem  F1 = Fahrschule: gefuehrtes Tutorial mit Aufgaben zum Ausprobieren
rem  Fenster verschieben: obere Leiste ziehen
rem  Rechtsklick: Strecke, Mehrspieler, Schwierigkeit, Runden
rem  Strecken: Waldkurs, Nuerburgring GP, Circuit de Monaco mit Hafen und Stadt
rem  und Weihnachtsdorf im Schnee - dort fahren alle mit Rentierschlitten
rem  Mehrspieler und Logdatei im gemeinsamen Ordner, Einstellung siehe $status unten
rem  https://github.com/LOXZ/Mini-Race
rem ==========================================
set "SELF=%~f0"
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "Invoke-Expression ([IO.File]::ReadAllText($env:SELF))"
exit /b
#>

Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# ---------- Einstellungen ----------
# Gemeinsamer Ordner fuer Mehrspieler und die Logdatei Rennen_Log.csv.
# Fuer Rennen ueber mehrere PCs hier einen Ordner eintragen, auf den alle
# Mitspieler Lese- und Schreibrechte haben, zum Beispiel:
#   $status = '\\server\freigabe\Spiele'
# Leer lassen = alles bleibt auf diesem PC (Ordner %APPDATA%\MiniRennen).
$status = ''

if ([string]::IsNullOrWhiteSpace($status)) { $status = [IO.Path]::Combine($env:APPDATA, 'MiniRennen') }
try { if (-not [IO.Directory]::Exists($status)) { [void][IO.Directory]::CreateDirectory($status) } } catch { }

# Name, der im Mehrspieler und in der Logdatei erscheint (z. B. 'Alex' eintragen)
$meinName = $env:USERNAME

# ---------- Spiel (C#, wird beim Start einmal kompiliert) ----------
$code = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;

public class RennAuto
{
    public string Name;
    public Color Farbe;
    public bool Spieler, Fern;
    public float X, Y, Winkel, Tempo;
    public float MaxTempo, Beschl, Kurve, Versatz;
    public int Idx, Fortschritt, Runden = -1;
    public bool ImZiel, Verloren, Abkuerzung, AufStrecke = true;
    public double ZielZeit, RundenStart, BesteRunde = -1, LetzteRunde = -1;
    public float Abstand, Haengt, Rueck;
}

public class StreckenDef
{
    public string Name;
    public float Halb;
    public float[] P;
    public int Stil;                    // 0 = Wiese mit Baeumen, 1 = Stadt am Hafen (Monaco), 2 = Weihnachtsdorf im Schnee
    public StreckenDef(string name, float halb, float[] p) { Name = name; Halb = halb; P = p; }
    public StreckenDef(string name, float halb, float[] p, int stil) { Name = name; Halb = halb; P = p; Stil = stil; }
}

// ================= Mehrspieler ueber Dateien im gemeinsamen Ordner =================
// Jede Probe ist der Zustand eines Mitspielers zu einem Zeitpunkt seiner eigenen Uhr
public class Probe
{
    public string Name;
    public long RennId;
    public double T, Empfang;           // Sendezeit (Uhr des Mitspielers), Empfangszeit (eigene Uhr)
    public float X, Y, W, Tempo;
    public int Fortschritt, Runden;
    public bool ImZiel;
    public double ZielZeit, Beste;
}

public class Einladung
{
    public long RennId, StartTicks;
    public int Strecke, Runden;
    public string Host;
}

public class Netz
{
    public const string VERSION = "v2";
    public string Status, Ordner, LogDatei, Ich, Fehler;
    public volatile bool Ok, ImRennen;
    readonly object sperre = new object();
    string eigene, geschrieben;
    List<Probe> eingang = new List<Probe>();
    Dictionary<string, double> zuletzt = new Dictionary<string, double>();
    string[] bekannte = new string[0];
    Einladung einladung;
    volatile bool aktiv = true;
    string eigeneDatei;
    Thread sender;
    List<string> logPuffer = new List<string>();
    readonly object logSperre = new object();
    DateTime naechsterLog = DateTime.MinValue;
    Random zufall = new Random();
    static readonly CultureInfo INV = CultureInfo.InvariantCulture;

    // hochaufloesende Uhr in Sekunden (fuer Zeitstempel und Interpolation)
    public static double Uhr() { return Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency; }

    public Netz(string status, string ich)
    {
        Ich = Sauber(ich);
        if (string.IsNullOrEmpty(status)) { Fehler = "kein Ordner"; return; }
        Status = status;
        Ordner = Path.Combine(status, "Rennen");
        LogDatei = Path.Combine(status, "Rennen_Log.csv");
        eigeneDatei = Path.Combine(Ordner, "spieler_" + Dateiname(Ich) + ".txt");
        Thread t = new Thread(EmpfangsSchleife);
        t.IsBackground = true;
        t.Start();
        sender = new Thread(SendeSchleife);
        sender.IsBackground = true;
        sender.Start();
    }

    public static string Sauber(string s) { return (s ?? "?").Replace("|", "/").Replace("\r", "").Replace("\n", ""); }

    static string Dateiname(string s)
    {
        StringBuilder sb = new StringBuilder();
        foreach (char c in s) sb.Append(char.IsLetterOrDigit(c) || c == '-' ? c : '_');
        return sb.ToString();
    }

    // Inhalt mit fester Laenge ueberschreiben (ohne die Datei vorher zu leeren),
    // so liest ein Mitspieler nie eine halb leere Datei
    static void Schreibe(string datei, string text)
    {
        byte[] b = Encoding.UTF8.GetBytes(text.PadRight(Math.Max(240, text.Length + 8)) + "\n");
        using (FileStream fs = new FileStream(datei, FileMode.OpenOrCreate, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete, 4096, FileOptions.WriteThrough))
        {
            fs.Write(b, 0, b.Length);
            if (fs.Length > b.Length) fs.SetLength(b.Length);
        }
    }

    static string Lese(string datei)
    {
        using (FileStream fs = new FileStream(datei, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 4096))
        using (StreamReader sr = new StreamReader(fs, Encoding.UTF8)) return sr.ReadToEnd();
    }

    // eigener Stand: fester Takt von 50 ms (20 x pro Sekunde)
    void SendeSchleife()
    {
        double naechst = Uhr();
        while (aktiv)
        {
            try
            {
                string zeile;
                lock (sperre) zeile = eigene;
                if (Ok && zeile != null && zeile != geschrieben) { Schreibe(eigeneDatei, zeile); geschrieben = zeile; }
            }
            catch (Exception ex) { Fehler = ex.Message; }
            naechst = Takt(naechst, 0.050);
        }
    }

    // Mitspieler: fester Takt von 25 ms; Einladungen und Logdatei nebenbei
    void EmpfangsSchleife()
    {
        int runde = 0;
        double naechst = Uhr();
        while (aktiv)
        {
            try
            {
                if (!Ok)
                {
                    if (!Directory.Exists(Status)) throw new DirectoryNotFoundException(Status);
                    Directory.CreateDirectory(Ordner);
                    Ok = true;
                }
                if (ImRennen)
                {
                    if (runde % 20 == 0) LeseEinladung();
                    LeseAndere(runde % 40 == 0);
                }
                else if (runde % 40 == 0) LeseEinladung();
                Fehler = null;
                if (DateTime.Now >= naechsterLog)
                {
                    // gesperrt (z. B. gerade in Excel offen)? spaeter nochmal versuchen
                    try { SchreibeLog(); }
                    catch { naechsterLog = DateTime.Now.AddMilliseconds(1500 + zufall.Next(1500)); }
                }
            }
            catch (Exception ex) { Fehler = ex.Message; if (!Ok) Thread.Sleep(3000); }
            runde++;
            naechst = Takt(naechst, 0.025);
        }
    }

    // bis zum naechsten Taktzeitpunkt warten; wer zu weit zurueckliegt, faengt neu an
    static double Takt(double naechst, double abstand)
    {
        naechst += abstand;
        double warte = naechst - Uhr();
        if (warte > 0.001) Thread.Sleep((int)(warte * 1000));
        else if (warte < -0.2) naechst = Uhr();
        return naechst;
    }

    void LeseAndere(bool verzeichnis)
    {
        // Ordnerinhalt nur einmal pro Sekunde abfragen, die bekannten Dateien bei jedem Takt
        if (verzeichnis)
        {
            List<string> l = new List<string>();
            foreach (string f in Directory.GetFiles(Ordner, "spieler_*.txt"))
                if (!string.Equals(f, eigeneDatei, StringComparison.OrdinalIgnoreCase)) l.Add(f);
            bekannte = l.ToArray();
        }
        foreach (string f in bekannte)
        {
            Probe p = null;
            try { p = Parse(Lese(f)); } catch { }
            if (p == null || p.Name == Ich) continue;
            double t;
            bool neu = !zuletzt.TryGetValue(f, out t) || p.T > t || p.T < t - 5;   // neuer Stand (oder anderer Rechnerstart)
            if (!neu) continue;
            zuletzt[f] = p.T;
            p.Empfang = Uhr();
            lock (sperre) { eingang.Add(p); if (eingang.Count > 600) eingang.RemoveRange(0, 300); }
        }
    }

    static Probe Parse(string t)
    {
        string[] p = t.Trim().Split('|');
        if (p.Length < 13 || p[0] != VERSION) return null;
        Probe e = new Probe();
        e.RennId = long.Parse(p[1], INV);
        e.Name = p[2];
        e.T = double.Parse(p[3], INV);
        e.X = float.Parse(p[4], INV); e.Y = float.Parse(p[5], INV);
        e.W = float.Parse(p[6], INV); e.Tempo = float.Parse(p[7], INV);
        e.Fortschritt = int.Parse(p[8], INV); e.Runden = int.Parse(p[9], INV);
        e.ImZiel = p[10] == "1";
        e.ZielZeit = double.Parse(p[11], INV); e.Beste = double.Parse(p[12], INV);
        return e;
    }

    void LeseEinladung()
    {
        string datei = Path.Combine(Ordner, "start.txt");
        if (!File.Exists(datei)) return;
        string[] p = Lese(datei).Trim().Split('|');
        if (p.Length < 5) return;
        Einladung e = new Einladung();
        e.RennId = long.Parse(p[0], INV);
        e.Strecke = int.Parse(p[1], INV);
        e.Runden = int.Parse(p[2], INV);
        e.StartTicks = long.Parse(p[3], INV);
        e.Host = p[4].Trim();
        lock (sperre) einladung = e;
    }

    public void SetzeEigene(string zeile) { lock (sperre) eigene = zeile; }

    // neu empfangene Proben abholen
    public List<Probe> HoleProben()
    {
        lock (sperre)
        {
            List<Probe> l = eingang;
            eingang = new List<Probe>();
            return l;
        }
    }

    public Einladung AktuelleEinladung() { lock (sperre) return einladung; }

    public void Ausschreiben(Einladung e)
    {
        lock (sperre) einladung = e;
        string text = string.Join("|", new string[] {
            e.RennId.ToString(INV), e.Strecke.ToString(INV), e.Runden.ToString(INV), e.StartTicks.ToString(INV), Sauber(e.Host) });
        ThreadPool.QueueUserWorkItem(delegate {
            try { Schreibe(Path.Combine(Ordner, "start.txt"), text); } catch (Exception ex) { Fehler = ex.Message; }
        });
    }

    // Ergebniszeile vormerken; der Hintergrund-Thread schreibt sie in die Logdatei
    public void Protokoll(string zeile)
    {
        if (LogDatei == null) return;
        lock (sperre) logPuffer.Add(zeile);
    }

    // exklusiv anhaengen, damit sich zwei PCs nicht gegenseitig ueberschreiben
    void SchreibeLog()
    {
        lock (logSperre)
        {
            List<string> zeilen;
            lock (sperre) { if (logPuffer.Count == 0) return; zeilen = new List<string>(logPuffer); }
            if (!Directory.Exists(Status)) throw new DirectoryNotFoundException(Status);
            bool neu = !File.Exists(LogDatei);
            using (FileStream fs = new FileStream(LogDatei, FileMode.Append, FileAccess.Write, FileShare.Read))
            using (StreamWriter sw = new StreamWriter(fs, new UTF8Encoding(true)))
            {
                if (neu || fs.Length == 0) sw.WriteLine("Datum;Strecke;Modus;Fahrer;Platz;Zeit;Beste Runde");
                foreach (string z in zeilen) sw.WriteLine(z);
            }
            lock (sperre) logPuffer.RemoveRange(0, zeilen.Count);
        }
    }

    public void Stop()
    {
        aktiv = false;
        if (sender != null) sender.Join(600);   // laufenden Schreibvorgang abwarten, dann eigene Datei loeschen
        try { if (eigeneDatei != null && File.Exists(eigeneDatei)) File.Delete(eigeneDatei); } catch { }
        for (int i = 0; i < 4; i++)
        {
            try { SchreibeLog(); break; } catch { Thread.Sleep(250); }
        }
    }
}

// Mitspieler mit Puffer der letzten Proben; angezeigt wird leicht verzoegert und dazwischen interpoliert
public class FernFahrer
{
    public string Name;
    public List<Probe> Proben = new List<Probe>();
    public double Versatz, Schwankung, Verzug = 0.12, LetzterEmpfang;
    public List<double> Spaet = new List<double>();     // Verspaetungen der letzten Proben
    public float AnzeigeX, AnzeigeY, AnzeigeW;
    public bool Angezeigt;
    public RennAuto Auto = new RennAuto();
}

// ================= Spiel =================
public class Renn
{
    public const int B = 960, H = 540, HUD = 32;
    public const float VMAX = 230f;
    public float HALB = 30f;            // halbe Streckenbreite (je Strecke)

    public static readonly StreckenDef[] Strecken = {
        new StreckenDef("Waldkurs", 30f, new float[] {
            480f, 482f, 300f, 484f, 165f, 474f, 92f, 410f, 95f, 310f, 150f, 240f, 250f, 255f, 330f, 330f,
            425f, 310f, 448f, 222f, 390f, 155f, 415f, 95f, 530f, 82f, 645f, 115f, 705f, 195f, 800f, 168f,
            880f, 212f, 884f, 330f, 830f, 432f, 690f, 482f
        }),
        new StreckenDef("N\u00fcrburgring GP", 16f, new float[] {
            732.2f, 403.5f, 615.5f, 331.6f, 580.0f, 308.9f, 565.9f, 297.2f, 552.5f, 285.8f, 524.5f, 259.9f, 522.1f, 253.6f, 528.0f, 245.8f,
            535.5f, 245.5f, 552.6f, 246.0f, 568.2f, 249.6f, 595.7f, 257.5f, 601.7f, 257.2f, 609.0f, 255.2f, 616.4f, 250.8f, 622.6f, 243.6f,
            626.2f, 236.8f, 628.0f, 229.3f, 627.8f, 221.1f, 614.1f, 184.4f, 606.6f, 170.5f, 599.4f, 158.3f, 591.3f, 150.0f, 585.2f, 145.8f,
            572.2f, 146.3f, 565.3f, 149.5f, 560.6f, 157.5f, 560.1f, 166.8f, 564.5f, 182.2f, 566.1f, 190.8f, 560.6f, 202.4f, 554.5f, 204.8f,
            538.6f, 207.1f, 514.8f, 209.7f, 475.7f, 211.9f, 455.8f, 212.7f, 438.6f, 213.3f, 426.9f, 212.8f, 385.6f, 208.9f, 346.0f, 206.0f,
            333.7f, 204.9f, 322.2f, 206.4f, 315.5f, 209.6f, 310.0f, 213.6f, 304.7f, 219.0f, 300.5f, 226.0f, 294.7f, 249.6f, 290.1f, 272.2f,
            287.1f, 279.2f, 282.7f, 283.6f, 273.2f, 287.7f, 262.8f, 287.5f, 255.1f, 282.5f, 235.8f, 260.0f, 209.0f, 230.5f, 194.8f, 216.8f,
            179.7f, 203.3f, 151.4f, 183.6f, 135.5f, 173.4f, 117.6f, 164.6f, 99.6f, 156.2f, 81.2f, 149.1f, 43.6f, 137.1f, 35.9f, 132.4f,
            31.7f, 125.9f, 30.2f, 119.9f, 30.7f, 112.7f, 33.6f, 106.0f, 38.4f, 100.8f, 44.8f, 97.8f, 51.3f, 96.5f, 58.4f, 97.5f,
            71.2f, 105.5f, 173.5f, 170.0f, 185.6f, 177.6f, 192.2f, 180.0f, 200.8f, 181.6f, 210.6f, 182.0f, 223.0f, 179.6f, 233.6f, 175.1f,
            249.4f, 165.4f, 257.8f, 162.0f, 272.3f, 158.6f, 284.7f, 158.4f, 407.4f, 168.9f, 460.9f, 173.4f, 481.7f, 174.3f, 487.9f, 171.8f,
            494.6f, 166.1f, 498.3f, 158.2f, 511.5f, 88.6f, 516.0f, 79.9f, 521.3f, 74.6f, 528.1f, 70.7f, 538.1f, 67.8f, 545.1f, 67.9f,
            553.3f, 69.8f, 566.4f, 76.0f, 643.3f, 114.8f, 720.0f, 153.2f, 725.9f, 157.9f, 732.9f, 164.0f, 739.9f, 172.8f, 759.6f, 208.6f,
            842.8f, 367.6f, 853.7f, 365.9f, 859.9f, 363.0f, 870.7f, 369.3f, 890.2f, 395.0f, 899.4f, 411.7f, 927.7f, 469.8f, 929.8f, 478.7f,
            927.7f, 487.7f, 922.5f, 495.3f, 917.1f, 499.8f, 911.7f, 502.3f, 903.1f, 504.2f, 894.5f, 503.3f, 793.4f, 441.2f
        }),
        new StreckenDef("Circuit de Monaco", 16f, new float[] {
            108.1f, 232.4f, 130.1f, 195.9f, 146.4f, 173.5f, 159.8f, 157.0f, 174.7f, 140.6f, 187.0f, 130.6f, 198.9f, 122.2f, 205.7f, 116.7f,
            211.0f, 111.4f, 217.2f, 101.9f, 221.1f, 96.2f, 231.7f, 95.4f, 245.2f, 100.9f, 255.7f, 107.9f, 270.9f, 116.4f, 292.2f, 128.1f,
            311.7f, 137.6f, 365.0f, 156.7f, 394.4f, 167.9f, 419.6f, 180.6f, 435.9f, 190.6f, 451.1f, 195.0f, 497.9f, 203.9f, 517.7f, 208.8f,
            543.6f, 220.0f, 564.1f, 230.9f, 584.0f, 240.9f, 596.6f, 244.7f, 614.2f, 245.9f, 632.7f, 242.7f, 645.3f, 237.8f, 655.0f, 230.0f,
            661.9f, 219.6f, 667.0f, 208.9f, 670.9f, 195.7f, 673.1f, 182.1f, 669.6f, 170.3f, 667.2f, 157.7f, 665.8f, 151.8f, 667.0f, 135.6f,
            670.8f, 128.1f, 676.6f, 123.2f, 686.5f, 117.8f, 694.4f, 114.7f, 716.3f, 108.6f, 831.5f, 72.4f, 839.6f, 69.7f, 846.9f, 72.3f,
            852.6f, 79.7f, 854.7f, 87.6f, 853.6f, 96.8f, 849.0f, 104.7f, 844.8f, 110.9f, 841.8f, 116.3f, 836.0f, 125.0f, 830.0f, 134.0f,
            826.0f, 146.0f, 829.1f, 157.5f, 837.5f, 165.9f, 849.0f, 169.0f, 860.5f, 165.9f, 868.9f, 157.5f, 872.0f, 146.0f, 872.0f, 134.0f,
            873.5f, 123.5f, 878.0f, 116.5f, 886.5f, 116.5f, 894.1f, 118.7f, 902.0f, 120.7f, 912.7f, 123.9f, 922.5f, 130.0f, 925.6f, 136.0f,
            921.9f, 144.9f, 888.1f, 187.9f, 848.2f, 228.4f, 820.0f, 252.2f, 797.1f, 267.1f, 766.3f, 280.8f, 736.1f, 289.4f, 695.6f, 297.4f,
            648.8f, 293.6f, 622.6f, 289.0f, 572.8f, 279.2f, 541.5f, 269.6f, 498.2f, 251.4f, 471.6f, 237.8f, 457.3f, 231.0f, 450.0f, 236.2f,
            442.3f, 241.8f, 435.6f, 239.7f, 427.1f, 235.5f, 422.2f, 224.7f, 344.9f, 181.3f, 308.3f, 162.0f, 274.4f, 144.6f, 265.0f, 139.8f,
            258.7f, 136.7f, 251.7f, 137.9f, 236.2f, 145.7f, 222.0f, 153.9f, 208.9f, 162.8f, 200.8f, 170.1f, 187.9f, 183.6f, 169.1f, 209.2f,
            164.7f, 215.8f, 164.1f, 228.5f, 168.1f, 240.7f, 170.0f, 249.9f, 168.4f, 257.1f, 163.6f, 265.8f, 133.4f, 327.3f, 128.9f, 338.7f,
            124.2f, 346.2f, 111.4f, 347.5f, 104.2f, 346.2f, 95.6f, 357.6f, 88.8f, 379.7f, 84.7f, 397.1f, 82.7f, 411.8f, 82.4f, 432.7f,
            85.7f, 453.8f, 90.9f, 465.4f, 97.6f, 477.4f, 101.0f, 483.3f, 98.1f, 498.7f, 86.8f, 501.7f, 62.9f, 492.3f, 50.3f, 485.9f,
            42.8f, 480.7f, 36.9f, 475.0f, 35.0f, 468.8f, 38.7f, 458.2f, 41.3f, 452.6f, 43.7f, 445.2f, 42.5f, 423.1f, 43.8f, 403.7f,
            44.5f, 389.1f, 51.4f, 365.2f, 74.3f, 301.7f, 82.5f, 281.8f, 92.7f, 261.6f
        }, 1),
        new StreckenDef("Weihnachtsdorf", 24f, new float[] {
            450.0f, 492.0f, 620.0f, 492.0f, 760.0f, 482.0f, 850.0f, 450.0f, 900.0f, 390.0f, 905.0f, 310.0f, 858.0f, 256.0f, 898.0f, 194.0f,
            905.0f, 128.0f, 862.0f, 78.0f, 780.0f, 72.0f, 700.0f, 80.0f, 622.0f, 92.0f, 577.0f, 132.0f, 566.0f, 200.0f, 522.0f, 250.0f,
            460.0f, 247.0f, 420.0f, 202.0f, 416.0f, 132.0f, 372.0f, 92.0f, 290.0f, 78.0f, 200.0f, 78.0f, 128.0f, 96.0f, 86.0f, 152.0f,
            94.0f, 222.0f, 166.0f, 262.0f, 196.0f, 322.0f, 166.0f, 386.0f, 110.0f, 428.0f, 128.0f, 476.0f, 230.0f, 494.0f, 330.0f, 494.0f
        }, 2)
    };

    public int StreckeNr;
    public List<PointF> Pts = new List<PointF>();
    public float[] Richtung, Profil;
    public int N;

    public List<RennAuto> Autos = new List<RennAuto>();
    public List<RennAuto> ZielListe = new List<RennAuto>();
    public List<RennAuto> Fern = new List<RennAuto>();
    Dictionary<string, FernFahrer> fahrer = new Dictionary<string, FernFahrer>();
    public RennAuto Spieler;

    public int Zustand;                 // 0 = Countdown/Warten, 1 = Rennen, 2 = Spieler im Ziel
    public int Modus;                   // 0 = Einzelrennen gegen Computer, 1 = Mehrspieler
    public bool Pause, Gas, Bremse, Links, Rechts, AllesKI;
    public int RundenZiel = 3;
    public float KiFaktor = 0.90f;
    public double Zeit, CountdownStart, RennStart;
    public long RennId, StartTicks;
    public Netz Netz;
    public string Ich;
    string meldung;
    DateTime meldungBis;
    bool protokolliert;
    double protokollAb;

    Bitmap hintergrund, hintergrund2;  // im Weihnachtsdorf zwei Bilder: die Lichterketten blinken abwechselnd
    Font fHud = new Font("Segoe UI", 10f, FontStyle.Bold);
    Font fKlein = new Font("Segoe UI", 8f);
    Font fName = new Font("Segoe UI", 7f, FontStyle.Bold);
    Font fMittel = new Font("Segoe UI", 18f, FontStyle.Bold);
    Font fGross = new Font("Segoe UI", 54f, FontStyle.Bold);
    Font fListe = new Font("Consolas", 11f, FontStyle.Bold);
    SolidBrush gelbB = new SolidBrush(Color.FromArgb(255, 200, 0));
    SolidBrush grauB = new SolidBrush(Color.FromArgb(150, 150, 150));
    SolidBrush hellB = new SolidBrush(Color.FromArgb(210, 210, 210));

    static readonly string[] Namen = { "Blitz", "Turbo", "Rakete", "Du" };
    static readonly string[] WinterNamen = { "Rudolph", "Komet", "Donner", "Du" };
    static readonly Color SpielerFarbe = Color.FromArgb(225, 30, 30);
    static readonly Color[] Farben = {
        Color.FromArgb(40, 110, 235), Color.FromArgb(245, 200, 0), Color.FromArgb(30, 175, 85),
        Color.FromArgb(255, 140, 30), Color.FromArgb(160, 80, 220), Color.FromArgb(0, 200, 210),
        Color.FromArgb(240, 100, 170), Color.FromArgb(235, 235, 235) };
    static readonly float[] KiTempo = { 1.00f, 0.97f, 0.94f };
    static readonly CultureInfo INV = CultureInfo.InvariantCulture;

    public Renn(string status, string ich)
    {
        Ich = Netz.Sauber(string.IsNullOrEmpty(ich) ? "Spieler" : ich);
        Netz = new Netz(status, Ich);
        WaehleStrecke(3);                   // Startstrecke: 0 Waldkurs, 1 Nuerburgring GP, 2 Circuit de Monaco, 3 Weihnachtsdorf
        NeuesRennen();
    }

    public string StreckenName { get { return Strecken[StreckeNr].Name; } }

    public void WaehleStrecke(int nr)
    {
        StreckeNr = Math.Max(0, Math.Min(Strecken.Length - 1, nr));
        HALB = Strecken[StreckeNr].Halb;
        BaueStrecke();
        BaueProfil();
        ZeichneHintergrund();
        fsWunsch = StreckeNr;
    }

    void Melde(string text) { meldung = text; meldungBis = DateTime.Now.AddSeconds(4); }

    // ================= Strecke =================
    void BaueStrecke()
    {
        float[] d = Strecken[StreckeNr].P;
        PointF[] k = new PointF[d.Length / 2];
        for (int i = 0; i < k.Length; i++) k[i] = new PointF(d[2 * i], d[2 * i + 1]);

        // Catmull-Rom-Spline durch die Kontrollpunkte
        List<PointF> dicht = new List<PointF>();
        int n = k.Length;
        int teile = n > 40 ? 6 : 24;
        for (int i = 0; i < n; i++)
        {
            PointF p0 = k[(i - 1 + n) % n], p1 = k[i], p2 = k[(i + 1) % n], p3 = k[(i + 2) % n];
            for (int s = 0; s < teile; s++)
            {
                float t = s / (float)teile, t2 = t * t, t3 = t2 * t;
                float x = 0.5f * (2 * p1.X + (-p0.X + p2.X) * t + (2 * p0.X - 5 * p1.X + 4 * p2.X - p3.X) * t2 + (-p0.X + 3 * p1.X - 3 * p2.X + p3.X) * t3);
                float y = 0.5f * (2 * p1.Y + (-p0.Y + p2.Y) * t + (2 * p0.Y - 5 * p1.Y + 4 * p2.Y - p3.Y) * t2 + (-p0.Y + 3 * p1.Y - 3 * p2.Y + p3.Y) * t3);
                dicht.Add(new PointF(x, y));
            }
        }

        // gleichmaessig alle 6 Pixel neu abtasten
        const float ABST = 6f;
        Pts.Clear();
        Pts.Add(dicht[0]);
        float seit = 0f;
        for (int i = 0; i < dicht.Count; i++)
        {
            PointF a = dicht[i], b = dicht[(i + 1) % dicht.Count];
            float dx = b.X - a.X, dy = b.Y - a.Y;
            float len = (float)Math.Sqrt(dx * dx + dy * dy);
            if (len < 0.0001f) continue;
            float pos = ABST - seit;
            while (pos <= len)
            {
                Pts.Add(new PointF(a.X + dx * pos / len, a.Y + dy * pos / len));
                pos += ABST;
            }
            seit = len - (pos - ABST);
        }
        PointF l = Pts[Pts.Count - 1], f = Pts[0];
        if (Math.Sqrt((l.X - f.X) * (l.X - f.X) + (l.Y - f.Y) * (l.Y - f.Y)) < ABST * 0.5) Pts.RemoveAt(Pts.Count - 1);
        N = Pts.Count;

        // zu enge Haarnadeln etwas aufweiten, damit die Autos sie fahren koennen
        for (int it = 0; it < 80; it++)
        {
            bool geaendert = false;
            PointF[] q = Pts.ToArray();
            for (int i = 0; i < N; i++)
            {
                if (Umkreis(Pts[(i - 3 + N) % N], Pts[i], Pts[(i + 3) % N]) >= RMIN) continue;
                for (int nb = -2; nb <= 2; nb++)
                {
                    int j = (i + nb + N) % N;
                    PointF v = Pts[(j - 1 + N) % N], w = Pts[(j + 1) % N];
                    q[j] = new PointF(Pts[j].X * 0.5f + (v.X + w.X) * 0.25f, Pts[j].Y * 0.5f + (v.Y + w.Y) * 0.25f);
                }
                geaendert = true;
            }
            Pts = new List<PointF>(q);
            if (!geaendert) break;
        }
    }

    const float RMIN = 22f;

    static float Umkreis(PointF a, PointF b, PointF c)
    {
        float ab = (float)Math.Sqrt((a.X - b.X) * (a.X - b.X) + (a.Y - b.Y) * (a.Y - b.Y));
        float bc = (float)Math.Sqrt((b.X - c.X) * (b.X - c.X) + (b.Y - c.Y) * (b.Y - c.Y));
        float ca = (float)Math.Sqrt((c.X - a.X) * (c.X - a.X) + (c.Y - a.Y) * (c.Y - a.Y));
        float kreuz = Math.Abs((b.X - a.X) * (c.Y - a.Y) - (b.Y - a.Y) * (c.X - a.X));
        return kreuz < 0.0001f ? 99999f : ab * bc * ca / (2f * kreuz);
    }

    public static float Drehrate(float v)
    {
        float f = v / 50f;
        if (f > 1f) f = 1f;
        if (f < -1f) f = -1f;
        float hoch = 1f - 0.25f * Math.Max(0f, (Math.Abs(v) - 150f) / 100f);
        return 3.1f * f * hoch;
    }

    void BaueProfil()
    {
        Richtung = new float[N];
        for (int i = 0; i < N; i++)
        {
            PointF a = Pts[i], b = Pts[(i + 1) % N];
            Richtung[i] = (float)Math.Atan2(b.Y - a.Y, b.X - a.X);
        }
        // sicheres Kurventempo aus dem Kurvenradius
        Profil = new float[N];
        for (int i = 0; i < N; i++)
        {
            float dw = Math.Abs(NormWinkel(Richtung[(i + 3) % N] - Richtung[(i - 3 + N) % N]));
            float r = dw > 0.0001f ? 36f / dw : 99999f;
            float v = VMAX;
            while (v > 40f && v > r * 0.85f * Drehrate(v)) v -= 2f;
            Profil[i] = v;
        }
        // Bremszonen: rueckwaerts durchrechnen
        for (int runde = 0; runde < 2; runde++)
            for (int i = N - 1; i >= 0; i--)
            {
                float nx = Profil[(i + 1) % N];
                float grenze = (float)Math.Sqrt(nx * nx + 2f * 240f * 6f);
                if (Profil[i] > grenze) Profil[i] = grenze;
            }
    }

    public static float NormWinkel(float w)
    {
        while (w > Math.PI) w -= (float)(2 * Math.PI);
        while (w < -Math.PI) w += (float)(2 * Math.PI);
        return w;
    }

    float MinAbstand2(float x, float y)
    {
        float best = float.MaxValue;
        for (int i = 0; i < N; i++)
        {
            float dx = Pts[i].X - x, dy = Pts[i].Y - y;
            float d = dx * dx + dy * dy;
            if (d < best) best = d;
        }
        return best;
    }

    // Startplaetze versetzt in zwei Reihen (bis zu 8 Autos)
    void StartPlatz(int i, out float x, out float y, out float w, out int idx)
    {
        idx = ((N - 4 - i * 3) % N + N) % N;
        float seite = ((i % 2 == 0) ? -1f : 1f) * HALB * 0.4f;
        w = Richtung[idx];
        x = Pts[idx].X + (float)Math.Cos(w + Math.PI / 2) * seite;
        y = Pts[idx].Y + (float)Math.Sin(w + Math.PI / 2) * seite;
    }

    void ZeichneHintergrund()
    {
        if (hintergrund != null) hintergrund.Dispose();
        if (hintergrund2 != null) { hintergrund2.Dispose(); hintergrund2 = null; }
        hintergrund = new Bitmap(B, H, PixelFormat.Format32bppPArgb);
        bool stadt = Strecken[StreckeNr].Stil == 1, winter = Strecken[StreckeNr].Stil == 2;
        flocken.Clear(); spray.Clear(); lichter.Clear();
        using (Graphics g = Graphics.FromImage(hintergrund))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            if (stadt) ZeichneStadt(g); else if (winter) ZeichneWinter(g); else ZeichneLand(g);

            using (GraphicsPath pfad = new GraphicsPath())
            {
                pfad.AddPolygon(Pts.ToArray());
                if (stadt)
                {
                    // Gehweg bzw. Kaimauer und Leitplanken
                    using (Pen p = new Pen(Color.FromArgb(208, 200, 184), HALB * 2 + 24f))
                    { p.LineJoin = LineJoin.Round; g.DrawPath(p, pfad); }
                    using (Pen p = new Pen(Color.FromArgb(120, 122, 128), HALB * 2 + 15f))
                    { p.LineJoin = LineJoin.Round; g.DrawPath(p, pfad); }
                    using (Pen p = new Pen(Color.FromArgb(214, 216, 220), HALB * 2 + 12f))
                    { p.LineJoin = LineJoin.Round; g.DrawPath(p, pfad); }
                }
                if (winter)
                {
                    // Schneewall am Strassenrand
                    using (Pen p = new Pen(Color.FromArgb(196, 208, 230), HALB * 2 + 26f))
                    { p.LineJoin = LineJoin.Round; g.DrawPath(p, pfad); }
                    using (Pen p = new Pen(Color.FromArgb(250, 252, 255), HALB * 2 + 20f))
                    { p.LineJoin = LineJoin.Round; g.DrawPath(p, pfad); }
                }
                float rand = stadt ? 8f : (winter ? 9f : 10f);
                // Randsteine rot/weiss (im Weihnachtsdorf wie Zuckerstangen)
                using (Pen p = new Pen(Color.FromArgb(205, 35, 35), HALB * 2 + rand))
                { p.LineJoin = LineJoin.Round; g.DrawPath(p, pfad); }
                using (Pen p = new Pen(Color.White, HALB * 2 + rand))
                { p.LineJoin = LineJoin.Round; p.DashPattern = new float[] { 0.22f, 0.22f }; g.DrawPath(p, pfad); }
                // Asphalt (im Weihnachtsdorf festgefahrener Schnee)
                using (Pen p = new Pen(winter ? Color.FromArgb(128, 138, 158) : Color.FromArgb(78, 78, 84), HALB * 2))
                { p.LineJoin = LineJoin.Round; g.DrawPath(p, pfad); }
                // Mittellinie
                if (!winter)
                    using (Pen p = new Pen(Color.FromArgb(110, 255, 255, 255), HALB > 20 ? 2f : 1f))
                    { p.DashPattern = new float[] { 5f, 7f }; g.DrawPath(p, pfad); }
            }
            if (stadt) { ZeichneTunnel(g); ZeichnePalmen(g); }
            if (winter) ZeichneWinterDeko(g);

            // Startaufstellung (8 Plaetze)
            float br = HALB * 0.35f;
            using (Pen p = new Pen(Color.FromArgb(200, 255, 255, 255), HALB > 20 ? 2f : 1.5f))
                for (int i = 0; i < 8; i++)
                {
                    float x, y, w; int idx;
                    StartPlatz(i, out x, out y, out w, out idx);
                    GraphicsState gs = g.Save();
                    g.TranslateTransform(x, y);
                    g.RotateTransform(w * 57.29578f);
                    g.DrawLine(p, 15, -br, 15, br);
                    g.DrawLine(p, 15, -br, 10, -br);
                    g.DrawLine(p, 15, br, 10, br);
                    g.Restore(gs);
                }

            // Start-/Ziellinie (Schachbrett)
            GraphicsState s0 = g.Save();
            g.TranslateTransform(Pts[0].X, Pts[0].Y);
            g.RotateTransform(Richtung[0] * 57.29578f);
            int felder = Math.Max(6, (int)(HALB * 2 / 6));
            float fg = HALB * 2 / felder;
            for (int i = 0; i < felder; i++)
                for (int j = 0; j < 2; j++)
                    g.FillRectangle(((i + j) % 2 == 0) ? Brushes.White : Brushes.Black, -fg + j * fg, -HALB + i * fg, fg, fg);
            g.Restore(s0);
        }
        if (winter)
        {
            using (Graphics g = Graphics.FromImage(hintergrund)) { g.SmoothingMode = SmoothingMode.AntiAlias; Abenddaemmerung(g); }
            // zweites Bild mit der anderen Lichtergruppe; die Bilder wechseln sich beim Zeichnen ab
            hintergrund2 = hintergrund.Clone(new Rectangle(0, 0, B, H), PixelFormat.Format32bppPArgb);
            using (Graphics g = Graphics.FromImage(hintergrund)) ZeichneLichter(g, 0);
            using (Graphics g = Graphics.FromImage(hintergrund2)) ZeichneLichter(g, 1);
        }
    }

    // Wiese mit Baeumen (Waldkurs, Nuerburgring)
    void ZeichneLand(Graphics g)
    {
        g.Clear(Color.FromArgb(52, 128, 52));
        Random r = new Random(7);
        using (SolidBrush b1 = new SolidBrush(Color.FromArgb(45, 115, 45)))
        using (SolidBrush b2 = new SolidBrush(Color.FromArgb(60, 140, 60)))
            for (int i = 0; i < 1600; i++)
                g.FillRectangle(i % 2 == 0 ? b1 : b2, r.Next(B), r.Next(HUD, H), 3, 3);

        using (SolidBrush st = new SolidBrush(Color.FromArgb(70, 0, 0, 0)))
        using (SolidBrush b1 = new SolidBrush(Color.FromArgb(25, 85, 30)))
        using (SolidBrush b2 = new SolidBrush(Color.FromArgb(40, 110, 40)))
        {
            int baeume = 0;
            for (int i = 0; i < 900 && baeume < 45; i++)
            {
                float x = r.Next(25, B - 25), y = r.Next(HUD + 25, H - 25);
                if (Math.Sqrt(MinAbstand2(x, y)) < HALB + 26) continue;
                float rad = r.Next(7, 13);
                g.FillEllipse(st, x - rad + 3, y - rad + 3, rad * 2, rad * 2);
                g.FillEllipse(b1, x - rad, y - rad, rad * 2, rad * 2);
                g.FillEllipse(b2, x - rad * 0.6f, y - rad * 0.7f, rad, rad);
                baeume++;
            }
        }
    }

    // ================= Monaco: Stadt am Hafen =================
    int Naechster(float x, float y)
    {
        int best = 0; float bd = float.MaxValue;
        for (int i = 0; i < N; i++)
        {
            float dx = Pts[i].X - x, dy = Pts[i].Y - y, d = dx * dx + dy * dy;
            if (d < bd) { bd = d; best = i; }
        }
        return best;
    }

    // Streckenpunkte von a bis b (in Fahrtrichtung)
    List<PointF> Abschnitt(int a, int b)
    {
        List<PointF> l = new List<PointF>();
        for (int i = a; i != b; i = (i + 1) % N) l.Add(Pts[i]);
        l.Add(Pts[b]);
        return l;
    }

    static PointF P(float x, float y) { return new PointF(x, y); }

    // Hafen und Meer: unterhalb von Tunnel, Schikane, Tabac und Schwimmbad, begrenzt vom Felsen (Le Rocher)
    static readonly PointF[] Kueste = {
        P(118, 478), P(170, 467), P(240, 459), P(300, 451), P(350, 441), P(392, 428),
        P(410, 437), P(404, 472), P(392, 540) };

    GraphicsPath WasserPfad()
    {
        List<PointF> w = Abschnitt(Naechster(912, 124), Naechster(93, 478));
        w.AddRange(Kueste);
        w.Add(P(B, H)); w.Add(P(B, 96));
        GraphicsPath gp = new GraphicsPath();
        gp.AddPolygon(w.ToArray());
        return gp;
    }

    void ZeichneStadt(Graphics g)
    {
        Random r = new Random(11);
        g.Clear(Color.FromArgb(186, 180, 168));            // Strassen und Plaetze
        using (SolidBrush b1 = new SolidBrush(Color.FromArgb(176, 170, 158)))
        using (SolidBrush b2 = new SolidBrush(Color.FromArgb(196, 190, 178)))
            for (int i = 0; i < 1400; i++)
                g.FillRectangle(i % 2 == 0 ? b1 : b2, r.Next(B), r.Next(HUD, H), 2, 2);

        using (GraphicsPath wasser = WasserPfad())
        {
            // Wasser mit Verlauf vom Hafen (hell) zum offenen Meer (dunkel)
            using (LinearGradientBrush wb = new LinearGradientBrush(P(180, 220), P(900, 540),
                Color.FromArgb(52, 150, 190), Color.FromArgb(16, 70, 128)))
            {
                wb.WrapMode = WrapMode.TileFlipXY;
                g.FillPath(wb, wasser);
            }
            using (Pen wp = new Pen(Color.FromArgb(60, 255, 255, 255), 1f))
                for (int i = 0; i < 320; i++)
                {
                    float x = r.Next(B), y = r.Next(HUD, H);
                    if (wasser.IsVisible(x, y)) g.DrawArc(wp, x, y, 9, 4, 200, 140);
                }

            // Felsenkueste von Le Rocher
            using (Pen kp = new Pen(Color.FromArgb(132, 120, 102), 6f)) { kp.LineJoin = LineJoin.Round; g.DrawLines(kp, Kueste); }
            using (Pen kp = new Pen(Color.FromArgb(166, 154, 134), 3f)) { kp.LineJoin = LineJoin.Round; g.DrawLines(kp, Kueste); }

            // Molen mit Leuchtfeuern
            Mole(g, new PointF[] { P(478, 262), P(500, 326), P(497, 386) }, Color.FromArgb(40, 170, 70));
            Mole(g, new PointF[] { P(402, 431), P(444, 416) }, Color.FromArgb(215, 40, 40));

            // Stege mit Yachten im Hafen
            float[] stege = { 215, 262, 309, 356, 403 };
            foreach (float sx in stege)
            {
                PointF a = P(sx, 150), e = P(sx - 22, 420);
                // Steg beginnt an der Kaimauer
                float t0 = 0;
                while (t0 < 1 && !wasser.IsVisible(a.X + (e.X - a.X) * t0, a.Y + (e.Y - a.Y) * t0)) t0 += 0.01f;
                t0 += 0.02f;
                float t1 = Math.Min(1f, t0 + 0.42f);
                PointF s1 = P(a.X + (e.X - a.X) * t0, a.Y + (e.Y - a.Y) * t0);
                PointF s2 = P(a.X + (e.X - a.X) * t1, a.Y + (e.Y - a.Y) * t1);
                using (Pen sp = new Pen(Color.FromArgb(196, 186, 166), 3f)) g.DrawLine(sp, s1, s2);
                float lang = (float)Math.Sqrt((s2.X - s1.X) * (s2.X - s1.X) + (s2.Y - s1.Y) * (s2.Y - s1.Y));
                float ux = (s2.X - s1.X) / lang, uy = (s2.Y - s1.Y) / lang;
                float grad = (float)(Math.Atan2(uy, ux) * 57.29578) + 90f;
                for (float d = 6; d < lang - 4; d += 9)
                    for (int seite = -1; seite <= 1; seite += 2)
                    {
                        if (r.Next(10) < 2) continue;
                        float l = r.Next(12, 21);
                        float mx = s1.X + ux * d - uy * seite * (l / 2 + 2), my = s1.Y + uy * d + ux * seite * (l / 2 + 2);
                        if (!wasser.IsVisible(mx, my) || Math.Sqrt(MinAbstand2(mx, my)) < HALB + 14 + l / 2) continue;
                        Yacht(g, mx, my, l, grad + (seite > 0 ? 0 : 180), false);
                    }
            }
            // grosse Yachten vor dem Hafen
            float[] gross = { 610, 410, -20, 760, 372, 10, 700, 478, -35, 862, 440, 25, 560, 505, 5, 905, 330, -60 };
            for (int i = 0; i < gross.Length; i += 3)
                if (Math.Sqrt(MinAbstand2(gross[i], gross[i + 1])) > HALB + 40)
                    Yacht(g, gross[i], gross[i + 1], 34 + r.Next(14), gross[i + 2], true);

            // Sonderbauten und Gaerten
            List<PointF> mitte = new List<PointF>();
            List<float> radius = new List<float>();
            Garten(g, r, 330, 488, 34, 16, mitte, radius);          // Jardins Saint-Martin
            Garten(g, r, 150, 515, 20, 12, mitte, radius);
            Palast(g, 232, 505, -8f, mitte, radius);                // Fuerstenpalast
            Casino(g, 738, 184, -24f, mitte, radius);              // Casino Monte-Carlo
            Garten(g, r, 470, 82, 30, 12, mitte, radius);
            Garten(g, r, 32, 300, 14, 40, mitte, radius);

            // dicht bebaute Stadt, Haeuser an den naechsten Strassenverlauf angelehnt
            Color[] farben = {
                Color.FromArgb(192, 96, 62), Color.FromArgb(206, 116, 76), Color.FromArgb(214, 168, 106),
                Color.FromArgb(228, 172, 150), Color.FromArgb(236, 210, 150), Color.FromArgb(236, 226, 204),
                Color.FromArgb(206, 204, 198), Color.FromArgb(242, 240, 234) };
            int haeuser = 0;
            for (int i = 0; i < 9000 && haeuser < 420; i++)
            {
                float x = r.Next(-10, B + 10), y = r.Next(HUD - 6, H + 10);
                float w = r.Next(12, 34), h = r.Next(10, 24);
                float rad = (float)Math.Sqrt(w * w + h * h) / 2f;
                if (wasser.IsVisible(x, y)) continue;
                int ni = Naechster(x, y);
                float dx = Pts[ni].X - x, dy = Pts[ni].Y - y;
                if (Math.Sqrt(dx * dx + dy * dy) < HALB + 13 + rad) continue;
                bool frei = true;
                for (int k = 0; k < mitte.Count && frei; k++)
                {
                    float ex = mitte[k].X - x, ey = mitte[k].Y - y;
                    if (Math.Sqrt(ex * ex + ey * ey) < (radius[k] + rad) * 0.8f) frei = false;
                }
                if (!frei) continue;
                float grad = Richtung[ni] * 57.29578f;
                double wr = Richtung[ni];
                bool nass = false;
                for (int k = 0; k < 4 && !nass; k++)
                {
                    float cx = (k % 2 == 0 ? -w : w) / 2f, cy = (k < 2 ? -h : h) / 2f;
                    float px = x + (float)(cx * Math.Cos(wr) - cy * Math.Sin(wr)), py = y + (float)(cx * Math.Sin(wr) + cy * Math.Cos(wr));
                    if (wasser.IsVisible(px, py)) nass = true;
                }
                if (nass) continue;
                Haus(g, r, x, y, w, h, grad, farben[r.Next(farben.Length)]);
                mitte.Add(P(x, y)); radius.Add(rad);
                haeuser++;
            }
        }
    }

    void Mole(Graphics g, PointF[] linie, Color feuer)
    {
        using (Pen p = new Pen(Color.FromArgb(120, 112, 98), 9f)) { p.LineJoin = LineJoin.Round; p.StartCap = p.EndCap = LineCap.Round; g.DrawLines(p, linie); }
        using (Pen p = new Pen(Color.FromArgb(214, 206, 190), 6f)) { p.LineJoin = LineJoin.Round; p.StartCap = p.EndCap = LineCap.Round; g.DrawLines(p, linie); }
        PointF e = linie[linie.Length - 1];
        g.FillEllipse(Brushes.White, e.X - 4, e.Y - 4, 8, 8);
        using (SolidBrush b = new SolidBrush(feuer)) g.FillEllipse(b, e.X - 2.2f, e.Y - 2.2f, 4.4f, 4.4f);
    }

    static void Schatten(Graphics g, float x, float y, float w, float h, float grad, int alpha)
    {
        GraphicsState s = g.Save();
        g.TranslateTransform(x + 3, y + 3);
        g.RotateTransform(grad);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(alpha, 0, 0, 0))) g.FillRectangle(b, -w / 2, -h / 2, w, h);
        g.Restore(s);
    }

    // Haus von oben: Ziegeldach mit First oder Flachdach mit Klimageraeten / Dachpool
    static void Haus(Graphics g, Random r, float x, float y, float w, float h, float grad, Color c)
    {
        Schatten(g, x, y, w, h, grad, 70);
        GraphicsState s = g.Save();
        g.TranslateTransform(x, y);
        g.RotateTransform(grad);
        RectangleF rc = new RectangleF(-w / 2, -h / 2, w, h);
        using (SolidBrush b = new SolidBrush(c)) g.FillRectangle(b, rc);
        bool ziegel = c.R > c.B + 40;
        if (ziegel)
        {
            using (SolidBrush b = new SolidBrush(Color.FromArgb(34, 0, 0, 0))) g.FillRectangle(b, -w / 2, -h / 2, w, h / 2);
            using (Pen p = new Pen(ControlPaint.Dark(c, 0.2f), 1f)) g.DrawLine(p, -w / 2 + 2, 0, w / 2 - 2, 0);
        }
        else
        {
            using (Pen p = new Pen(Color.FromArgb(90, 255, 255, 255), 1f)) g.DrawRectangle(p, -w / 2 + 1.5f, -h / 2 + 1.5f, w - 3, h - 3);
            if (w > 20 && h > 14 && r.Next(7) == 0)
            {
                using (SolidBrush b = new SolidBrush(Color.FromArgb(70, 200, 225))) g.FillRectangle(b, -w / 4, -h / 4, w / 2.5f, h / 3f);
                using (Pen p = new Pen(Color.White, 1f)) g.DrawRectangle(p, -w / 4, -h / 4, w / 2.5f, h / 3f);
            }
            else
                using (SolidBrush b = new SolidBrush(Color.FromArgb(150, 150, 150)))
                    for (int k = r.Next(3); k > 0; k--) g.FillRectangle(b, r.Next((int)(-w / 2 + 3), (int)(w / 2 - 5)), r.Next((int)(-h / 2 + 3), (int)(h / 2 - 5)), 3, 3);
        }
        using (Pen p = new Pen(ControlPaint.Dark(c, 0.25f), 1f)) g.DrawRectangle(p, rc.X, rc.Y, rc.Width, rc.Height);
        g.Restore(s);
    }

    // Yacht von oben, Bug in Blickrichtung
    static void Yacht(Graphics g, float x, float y, float l, float grad, bool gross)
    {
        GraphicsState s = g.Save();
        g.TranslateTransform(x, y);
        g.RotateTransform(grad);
        float b = l * (gross ? 0.26f : 0.36f);
        PointF[] rumpf = { P(-l / 2, -b / 2), P(l * 0.15f, -b / 2), P(l / 2, 0), P(l * 0.15f, b / 2), P(-l / 2, b / 2) };
        PointF[] schatten = new PointF[rumpf.Length];
        for (int i = 0; i < rumpf.Length; i++) schatten[i] = P(rumpf[i].X + 1.5f, rumpf[i].Y + 2f);
        using (SolidBrush sb = new SolidBrush(Color.FromArgb(60, 0, 20, 40))) g.FillPolygon(sb, schatten);
        using (SolidBrush wb = new SolidBrush(Color.FromArgb(250, 250, 250))) g.FillPolygon(wb, rumpf);
        using (Pen p = new Pen(Color.FromArgb(150, 160, 170), 0.8f)) g.DrawPolygon(p, rumpf);
        using (SolidBrush kb = new SolidBrush(Color.FromArgb(200, 212, 224))) g.FillRectangle(kb, -l * 0.34f, -b * 0.28f, l * 0.42f, b * 0.56f);
        if (gross)
        {
            using (SolidBrush kb = new SolidBrush(Color.FromArgb(236, 240, 244))) g.FillRectangle(kb, -l * 0.26f, -b * 0.18f, l * 0.26f, b * 0.36f);
            using (Pen p = new Pen(Color.FromArgb(60, 72, 90), 1f)) g.DrawLine(p, -l * 0.32f, -b * 0.28f, l * 0.06f, -b * 0.28f);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(70, 190, 220))) g.FillRectangle(pb, -l * 0.47f, -b * 0.2f, l * 0.1f, b * 0.4f);
        }
        g.Restore(s);
    }

    static void Garten(Graphics g, Random r, float x, float y, float rx, float ry, List<PointF> mitte, List<float> radius)
    {
        using (SolidBrush b = new SolidBrush(Color.FromArgb(92, 148, 78))) g.FillEllipse(b, x - rx, y - ry, rx * 2, ry * 2);
        using (SolidBrush st = new SolidBrush(Color.FromArgb(60, 0, 0, 0)))
        using (SolidBrush b1 = new SolidBrush(Color.FromArgb(40, 104, 48)))
        using (SolidBrush b2 = new SolidBrush(Color.FromArgb(70, 136, 62)))
            for (int i = 0; i < (int)(rx * ry / 40) + 2; i++)
            {
                double a = r.NextDouble() * Math.PI * 2, d = Math.Sqrt(r.NextDouble()) * 0.75;
                float tx = x + (float)(Math.Cos(a) * rx * d), ty = y + (float)(Math.Sin(a) * ry * d), tr = r.Next(3, 6);
                g.FillEllipse(st, tx - tr + 2, ty - tr + 2, tr * 2, tr * 2);
                g.FillEllipse(b1, tx - tr, ty - tr, tr * 2, tr * 2);
                g.FillEllipse(b2, tx - tr * 0.6f, ty - tr * 0.7f, tr, tr);
            }
        mitte.Add(P(x, y)); radius.Add(Math.Max(rx, ry));
    }

    // Casino de Monte-Carlo: helles Gebaeude mit gruenen Kuppeln, davor Garten mit Brunnen
    static void Casino(Graphics g, float x, float y, float grad, List<PointF> mitte, List<float> radius)
    {
        Schatten(g, x, y, 50, 26, grad, 80);
        GraphicsState s = g.Save();
        g.TranslateTransform(x, y);
        g.RotateTransform(grad);
        Color stein = Color.FromArgb(240, 228, 200), kupfer = Color.FromArgb(92, 156, 132);
        using (SolidBrush b = new SolidBrush(stein)) g.FillRectangle(b, -25, -13, 50, 26);
        using (Pen p = new Pen(Color.FromArgb(170, 150, 112), 1f)) g.DrawRectangle(p, -25, -13, 50, 26);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(222, 206, 170))) g.FillRectangle(b, -21, -9, 42, 18);
        using (SolidBrush k = new SolidBrush(kupfer))
        using (Pen p = new Pen(Color.FromArgb(52, 104, 86), 1f))
        {
            foreach (float tx in new float[] { -22, 16 })
            {
                g.FillRectangle(k, tx, -16, 6, 6); g.DrawRectangle(p, tx, -16, 6, 6);
            }
            g.FillEllipse(k, -7, -7, 14, 14); g.DrawEllipse(p, -7, -7, 14, 14);
        }
        using (SolidBrush hl = new SolidBrush(Color.FromArgb(150, 210, 190))) g.FillEllipse(hl, -4, -5, 5, 5);
        // Garten mit Brunnen vor dem Eingang
        using (SolidBrush b = new SolidBrush(Color.FromArgb(96, 156, 80))) g.FillEllipse(b, -18, 15, 36, 18);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(214, 206, 190))) g.FillEllipse(b, -6, 18, 12, 12);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(80, 180, 220))) g.FillEllipse(b, -4, 20, 8, 8);
        g.Restore(s);
        mitte.Add(P(x, y + 6)); radius.Add(32);
    }

    // Fuerstenpalast auf dem Felsen: Innenhof, Zinnen und rot-weisse Flagge
    static void Palast(Graphics g, float x, float y, float grad, List<PointF> mitte, List<float> radius)
    {
        Schatten(g, x, y, 48, 30, grad, 80);
        GraphicsState s = g.Save();
        g.TranslateTransform(x, y);
        g.RotateTransform(grad);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(226, 204, 164))) g.FillRectangle(b, -24, -15, 48, 30);
        using (Pen p = new Pen(Color.FromArgb(160, 134, 96), 1f)) g.DrawRectangle(p, -24, -15, 48, 30);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(240, 232, 214))) g.FillRectangle(b, -14, -7, 28, 14);
        using (SolidBrush z = new SolidBrush(Color.FromArgb(180, 152, 110)))
            for (float zx = -22; zx < 22; zx += 5) { g.FillRectangle(z, zx, -15, 2.5f, 2.5f); g.FillRectangle(z, zx, 12.5f, 2.5f, 2.5f); }
        using (Pen p = new Pen(Color.FromArgb(90, 80, 70), 1f)) g.DrawLine(p, 20, -12, 20, -24);
        g.FillRectangle(Brushes.Red, 20.5f, -24, 8, 3);
        g.FillRectangle(Brushes.White, 20.5f, -21, 8, 3);
        g.Restore(s);
        mitte.Add(P(x, y)); radius.Add(30);
    }

    // Tunnel unter dem Hotel: dunkle Galerie mit Lampen an beiden Waenden
    void ZeichneTunnel(Graphics g)
    {
        int a = Naechster(888, 182), b = Naechster(612, 292);
        PointF[] t = Abschnitt(a, b).ToArray();
        using (Pen p = new Pen(Color.FromArgb(96, 90, 84), HALB * 2 + 24f)) { p.LineJoin = LineJoin.Round; g.DrawLines(p, t); }
        using (Pen p = new Pen(Color.FromArgb(46, 46, 52), HALB * 2 + 12f)) { p.LineJoin = LineJoin.Round; g.DrawLines(p, t); }
        using (Pen p = new Pen(Color.FromArgb(62, 62, 68), HALB * 2)) { p.LineJoin = LineJoin.Round; g.DrawLines(p, t); }
        using (SolidBrush schein = new SolidBrush(Color.FromArgb(60, 255, 210, 120)))
        using (SolidBrush lampe = new SolidBrush(Color.FromArgb(255, 224, 140)))
            for (int k = 0; k <= (b - a + N) % N; k += 3)
                for (int seite = -1; seite <= 1; seite += 2)
                {
                    int i = (a + k) % N;
                    float nx = -(float)Math.Sin(Richtung[i]) * seite * (HALB + 3), ny = (float)Math.Cos(Richtung[i]) * seite * (HALB + 3);
                    float lx = Pts[i].X + nx, ly = Pts[i].Y + ny;
                    g.FillEllipse(schein, lx - 4, ly - 4, 8, 8);
                    g.FillEllipse(lampe, lx - 1.3f, ly - 1.3f, 2.6f, 2.6f);
                }
        // Tunnelportale
        using (Pen p = new Pen(Color.FromArgb(150, 140, 126), 4f))
            foreach (int i in new int[] { a, b })
            {
                float nx = -(float)Math.Sin(Richtung[i]) * (HALB + 12), ny = (float)Math.Cos(Richtung[i]) * (HALB + 12);
                g.DrawLine(p, Pts[i].X - nx, Pts[i].Y - ny, Pts[i].X + nx, Pts[i].Y + ny);
            }
    }

    // Palmen entlang der Strassen
    void ZeichnePalmen(Graphics g)
    {
        Random r = new Random(5);
        int ta = Naechster(888, 182), tb = Naechster(612, 292);
        using (GraphicsPath wasser = WasserPfad())
            for (int i = 0; i < N; i += 6)
            {
                bool imTunnel = ta < tb ? (i >= ta - 4 && i <= tb + 4) : (i >= ta - 4 || i <= tb + 4);
                if (imTunnel) continue;
                int seite = (i / 6) % 2 == 0 ? 1 : -1;
                float nx = -(float)Math.Sin(Richtung[i]) * seite * (HALB + 17), ny = (float)Math.Cos(Richtung[i]) * seite * (HALB + 17);
                float x = Pts[i].X + nx, y = Pts[i].Y + ny;
                if (y < HUD + 4 || wasser.IsVisible(x, y) || Math.Sqrt(MinAbstand2(x, y)) < HALB + 14) continue;
                Palme(g, r, x, y);
            }
    }

    static void Palme(Graphics g, Random r, float x, float y)
    {
        using (SolidBrush st = new SolidBrush(Color.FromArgb(60, 0, 0, 0))) g.FillEllipse(st, x - 5, y - 3, 13, 12);
        float w0 = r.Next(360);
        using (SolidBrush d = new SolidBrush(Color.FromArgb(40, 112, 52)))
        using (SolidBrush h = new SolidBrush(Color.FromArgb(78, 156, 72)))
            for (int k = 0; k < 7; k++)
            {
                GraphicsState s = g.Save();
                g.TranslateTransform(x, y);
                g.RotateTransform(w0 + k * 360f / 7f);
                g.FillEllipse(k % 2 == 0 ? d : h, 0, -1.7f, 8.5f, 3.4f);
                g.Restore(s);
            }
        using (SolidBrush b = new SolidBrush(Color.FromArgb(120, 92, 56))) g.FillEllipse(b, x - 1.6f, y - 1.6f, 3.2f, 3.2f);
    }

    // ================= Weihnachtsdorf: Schnee, Markt, Kirche, See und Lichterketten =================
    List<float[]> lichter = new List<float[]>();        // x, y, R, G, B, Gruppe (0/1 blinken abwechselnd, 2 = immer an), Groesse
    List<float[]> flocken = new List<float[]>();        // Schneefall: x, y, Tempo, Groesse, Phase
    List<float[]> spray = new List<float[]>();          // Schnee hinter den Kufen: x, y, vx, vy, Alter
    List<float[]> schein = new List<float[]>();         // warmer Lichtschein auf dem Schnee: x, y, Breite, Hoehe, Deckkraft
    Random zufall = new Random();
    public bool Winter { get { return Strecken[StreckeNr].Stil == 2; } }

    static readonly PointF MARKT = new PointF(500, 372);
    const float MARKT_RX = 108f, MARKT_RY = 72f;
    static readonly PointF SEE = new PointF(62, 324);
    const float SEE_RX = 58f, SEE_RY = 50f;
    static readonly PointF KIRCHE = new PointF(494, 150);
    static readonly Color SCHNEE = Color.FromArgb(226, 233, 245);
    static readonly Color[] LichtFarben = {
        Color.FromArgb(255, 72, 60), Color.FromArgb(255, 214, 60), Color.FromArgb(70, 190, 255),
        Color.FromArgb(80, 230, 110), Color.FromArgb(255, 110, 215) };
    static readonly Color WARM = Color.FromArgb(255, 216, 130);

    void Licht(float x, float y, Color c, int gruppe, float groesse)
    {
        lichter.Add(new float[] { x, y, c.R, c.G, c.B, gruppe, groesse });
    }

    // bunte Lichterkette von a nach b
    void Kette(PointF a, PointF b, float abst, int start)
    {
        float dx = b.X - a.X, dy = b.Y - a.Y, l = (float)Math.Sqrt(dx * dx + dy * dy);
        int n = Math.Max(1, (int)(l / abst));
        for (int i = 0; i <= n; i++)
        {
            int k = start + i;
            Licht(a.X + dx * i / n, a.Y + dy * i / n, LichtFarben[k % LichtFarben.Length], k % 2, 1f);
        }
    }

    // Punkt aus Bauteil-Koordinaten (gedreht um grad) in Bildkoordinaten
    static PointF Welt(float x, float y, float grad, float lx, float ly)
    {
        double w = grad / 57.29578;
        return new PointF(x + (float)(lx * Math.Cos(w) - ly * Math.Sin(w)), y + (float)(lx * Math.Sin(w) + ly * Math.Cos(w)));
    }

    static PointF[] Zacken(float x, float y, float ra, float ri, int n, float dreh)
    {
        PointF[] p = new PointF[n * 2];
        for (int i = 0; i < n * 2; i++)
        {
            double a = dreh + i * Math.PI / n;
            float rr = i % 2 == 0 ? ra : ri;
            p[i] = new PointF(x + (float)Math.Cos(a) * rr, y + (float)Math.Sin(a) * rr);
        }
        return p;
    }

    // blaeulicher Schatten auf dem Schnee
    static void WSchatten(Graphics g, float x, float y, float w, float h, float grad, int alpha)
    {
        GraphicsState s = g.Save();
        g.TranslateTransform(x + 3, y + 3);
        g.RotateTransform(grad);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(alpha, 50, 64, 110))) g.FillRectangle(b, -w / 2, -h / 2, w, h);
        g.Restore(s);
    }

    bool Frei(float x, float y, float rad, List<PointF> mitte, List<float> radius, float faktor)
    {
        for (int k = 0; k < mitte.Count; k++)
        {
            float ex = mitte[k].X - x, ey = mitte[k].Y - y;
            if (Math.Sqrt(ex * ex + ey * ey) < (radius[k] + rad) * faktor) return false;
        }
        return true;
    }

    void ZeichneWinter(Graphics g)
    {
        Random r = new Random(24);
        lichter.Clear();
        schein.Clear();
        g.Clear(SCHNEE);
        // Schneeverwehungen und Glitzern
        using (SolidBrush b = new SolidBrush(Color.FromArgb(22, 120, 140, 190)))
            for (int i = 0; i < 60; i++)
            {
                float x = r.Next(-40, B), y = r.Next(HUD - 20, H), w = r.Next(40, 140);
                g.FillEllipse(b, x, y, w, w * 0.35f);
            }
        using (SolidBrush b1 = new SolidBrush(Color.FromArgb(206, 216, 234)))
        using (SolidBrush b2 = new SolidBrush(Color.FromArgb(250, 252, 255)))
            for (int i = 0; i < 1800; i++)
                g.FillRectangle(i % 3 == 0 ? b1 : b2, r.Next(B), r.Next(HUD, H), 2, 2);

        List<PointF> mitte = new List<PointF>();
        List<float> radius = new List<float>();
        ZeichneSee(g, r);
        mitte.Add(SEE); radius.Add(Math.Max(SEE_RX, SEE_RY) + 4);
        Marktplatz(g, r);
        mitte.Add(MARKT); radius.Add(MARKT_RY + 8);
        mitte.Add(new PointF(MARKT.X - 60, MARKT.Y)); radius.Add(MARKT_RY - 6);
        mitte.Add(new PointF(MARKT.X + 60, MARKT.Y)); radius.Add(MARKT_RY - 6);
        Kirche(g, KIRCHE.X, KIRCHE.Y);
        mitte.Add(new PointF(KIRCHE.X, KIRCHE.Y - 12)); radius.Add(26);
        mitte.Add(new PointF(KIRCHE.X, KIRCHE.Y + 22)); radius.Add(22);
        Karussell(g, 676, 360);
        mitte.Add(new PointF(676, 360)); radius.Add(20);
        foreach (PointF sm in new PointF[] { P(382, 330), P(616, 424), P(720, 300), P(200, 438) })
        {
            if (Math.Sqrt(MinAbstand2(sm.X, sm.Y)) < HALB + 22) continue;
            Schneemann(g, sm.X, sm.Y);
            mitte.Add(sm); radius.Add(9);
        }

        // Fachwerkhaeuser mit verschneiten Daechern entlang der Strassen
        Color[] daecher = {
            Color.FromArgb(150, 52, 40), Color.FromArgb(120, 70, 46), Color.FromArgb(82, 88, 104),
            Color.FromArgb(166, 84, 50), Color.FromArgb(104, 46, 46) };
        List<PointF> kamine = new List<PointF>();
        int haeuser = 0;
        for (int i = 0; i < 8000 && haeuser < 80; i++)
        {
            float x = r.Next(6, B - 6), y = r.Next(HUD + 6, H - 4);
            float w = r.Next(18, 31), h = r.Next(13, 19);
            float rad = (float)Math.Sqrt(w * w + h * h) / 2f;
            int ni = Naechster(x, y);
            float dx = Pts[ni].X - x, dy = Pts[ni].Y - y, d = (float)Math.Sqrt(dx * dx + dy * dy);
            if (d < HALB + 15 + rad || d > HALB + 15 + rad + 26) continue;
            if (!Frei(x, y, rad, mitte, radius, 0.95f)) continue;
            float grad = Richtung[ni] * 57.29578f;
            // Seite zur Strasse: dort haengt die Lichterkette
            double wr = Richtung[ni];
            float seite = (-(float)Math.Sin(wr) * dx + (float)Math.Cos(wr) * dy) > 0 ? 1f : -1f;
            WinterHaus(g, r, x, y, w, h, grad, daecher[r.Next(daecher.Length)], seite, r.Next(10) < 7, kamine);
            mitte.Add(P(x, y)); radius.Add(rad);
            haeuser++;
        }

        // Tannenwald in den Luecken
        int baeume = 0;
        for (int i = 0; i < 9000 && baeume < 170; i++)
        {
            float x = r.Next(-6, B + 6), y = r.Next(HUD - 4, H + 6);
            float rad = r.Next(6, 12);
            if (Math.Sqrt(MinAbstand2(x, y)) < HALB + 13 + rad) continue;
            if (!Frei(x, y, rad, mitte, radius, 0.9f)) continue;
            Tanne(g, x, y, rad, (float)(r.NextDouble() * Math.PI));
            mitte.Add(P(x, y)); radius.Add(rad);
            baeume++;
        }

        // Rauch aus den Kaminen (zieht nach rechts oben)
        using (SolidBrush rb = new SolidBrush(Color.FromArgb(46, 120, 126, 140)))
            foreach (PointF k in kamine)
                for (int j = 0; j < 4; j++)
                {
                    float rr = 2.5f + j * 1.6f;
                    g.FillEllipse(rb, k.X + j * 4.5f - rr, k.Y - j * 3.5f - rr, rr * 2, rr * 2);
                }
    }

    void ZeichneSee(Graphics g, Random r)
    {
        RectangleF rc = new RectangleF(SEE.X - SEE_RX, SEE.Y - SEE_RY, SEE_RX * 2, SEE_RY * 2);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(244, 248, 255))) g.FillEllipse(b, rc.X - 5, rc.Y - 5, rc.Width + 10, rc.Height + 10);
        using (LinearGradientBrush lb = new LinearGradientBrush(new PointF(rc.Left, rc.Top), new PointF(rc.Right, rc.Bottom),
            Color.FromArgb(188, 222, 242), Color.FromArgb(128, 178, 214)))
            g.FillEllipse(lb, rc);
        using (Pen p = new Pen(Color.FromArgb(150, 110, 160, 200), 1.2f)) g.DrawEllipse(p, rc);
        // Spruenge im Eis und Kurven der Schlittschuhlaeufer
        using (Pen p = new Pen(Color.FromArgb(150, 255, 255, 255), 1f))
        {
            g.DrawLines(p, new PointF[] { P(30, 300), P(44, 310), P(52, 306), P(70, 322), P(84, 318) });
            g.DrawLines(p, new PointF[] { P(52, 306), P(56, 292) });
            g.DrawArc(p, 30, 330, 60, 26, 190, 250);
            g.DrawArc(p, 46, 338, 34, 14, 10, 300);
            g.DrawArc(p, 66, 290, 36, 20, 120, 230);
        }
        // zwei Schlittschuhlaeufer mit Muetze
        Laeufer(g, 86, 344, Color.FromArgb(210, 40, 40));
        Laeufer(g, 48, 312, Color.FromArgb(40, 120, 210));
    }

    static void Laeufer(Graphics g, float x, float y, Color c)
    {
        using (SolidBrush s = new SolidBrush(Color.FromArgb(60, 30, 60, 110))) g.FillEllipse(s, x - 2, y + 1, 7, 4);
        using (SolidBrush b = new SolidBrush(c)) g.FillEllipse(b, x - 3, y - 3, 6, 6);
        g.FillEllipse(Brushes.White, x - 1.3f, y - 4.2f, 2.6f, 2.6f);
    }

    void Marktplatz(Graphics g, Random r)
    {
        RectangleF rc = new RectangleF(MARKT.X - MARKT_RX, MARKT.Y - MARKT_RY, MARKT_RX * 2, MARKT_RY * 2);
        // freigeraeumtes Pflaster mit Schneerand
        using (SolidBrush b = new SolidBrush(Color.FromArgb(244, 248, 255))) g.FillEllipse(b, rc.X - 6, rc.Y - 6, rc.Width + 12, rc.Height + 12);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(176, 168, 162))) g.FillEllipse(b, rc);
        using (Pen p = new Pen(Color.FromArgb(158, 150, 144), 1f))
            for (int k = 1; k < 6; k++)
            {
                float f = k / 6f;
                g.DrawEllipse(p, MARKT.X - MARKT_RX * f, MARKT.Y - MARKT_RY * f, MARKT_RX * 2 * f, MARKT_RY * 2 * f);
            }
        using (SolidBrush b1 = new SolidBrush(Color.FromArgb(190, 184, 178)))
        using (SolidBrush b2 = new SolidBrush(Color.FromArgb(230, 236, 246)))
            for (int i = 0; i < 500; i++)
            {
                double a = r.NextDouble() * Math.PI * 2, d = Math.Sqrt(r.NextDouble()) * 0.97;
                float x = MARKT.X + (float)(Math.Cos(a) * MARKT_RX * d), y = MARKT.Y + (float)(Math.Sin(a) * MARKT_RY * d);
                g.FillRectangle(d > 0.85 || i % 4 == 0 ? b2 : b1, x, y, 2, 2);
            }
        // Marktbuden im Kreis um den Baum, die Theke zeigt zum Baum
        for (int k = 0; k < 10; k++)
        {
            double a = (k * 36 + 18) * Math.PI / 180;
            float px = MARKT.X + (float)Math.Cos(a) * (MARKT_RX - 24), py = MARKT.Y + (float)Math.Sin(a) * (MARKT_RY - 16);
            float grad = (float)(Math.Atan2(MARKT_RY * Math.Cos(a), -MARKT_RX * Math.Sin(a)) * 57.29578);
            Bude(g, px, py, grad, k);
        }
        Weihnachtsbaum(g, r, MARKT.X, MARKT.Y);
    }

    // Marktbude von oben: gestreiftes Vordach oder verschneites Holzdach
    void Bude(Graphics g, float x, float y, float grad, int k)
    {
        // warmes Licht auf dem Pflaster vor der Theke
        PointF vor = Welt(x, y, grad, 0, 11);
        schein.Add(new float[] { vor.X, vor.Y, 24, 15, 70 });
        WSchatten(g, x, y, 22, 12, grad, 70);
        GraphicsState s = g.Save();
        g.TranslateTransform(x, y);
        g.RotateTransform(grad);
        if (k % 2 == 0)
        {
            g.FillRectangle(Brushes.White, -11, -6, 22, 12);
            using (SolidBrush rb = new SolidBrush(k % 4 == 0 ? Color.FromArgb(200, 36, 40) : Color.FromArgb(30, 120, 70)))
                for (float sx = -11; sx < 11; sx += 4.4f) g.FillRectangle(rb, sx, -6, 2.2f, 12);
        }
        else
        {
            using (SolidBrush hb = new SolidBrush(Color.FromArgb(124, 82, 50))) g.FillRectangle(hb, -11, -6, 22, 12);
            using (SolidBrush sb = new SolidBrush(Color.FromArgb(246, 249, 255))) g.FillRectangle(sb, -10, -5, 20, 7);
            using (SolidBrush sb = new SolidBrush(Color.FromArgb(214, 224, 242))) g.FillRectangle(sb, -10, 2, 20, 2.5f);
        }
        using (Pen p = new Pen(Color.FromArgb(90, 60, 40), 1f)) g.DrawRectangle(p, -11, -6, 22, 12);
        g.Restore(s);
        for (int i = 0; i <= 5; i++)
        {
            PointF l = Welt(x, y, grad, -10 + i * 4, 6.6f);
            Licht(l.X, l.Y, WARM, 2, 0.8f);
        }
    }

    // grosser Weihnachtsbaum von oben mit Kugeln, Lichterkette und Stern
    void Weihnachtsbaum(Graphics g, Random r, float x, float y)
    {
        using (SolidBrush s = new SolidBrush(Color.FromArgb(70, 40, 50, 80))) g.FillPolygon(s, Zacken(x + 6, y + 6, 31, 22, 9, 0));
        using (SolidBrush b = new SolidBrush(Color.FromArgb(18, 78, 46))) g.FillPolygon(b, Zacken(x, y, 31, 22, 9, 0));
        using (SolidBrush b = new SolidBrush(Color.FromArgb(28, 102, 58))) g.FillPolygon(b, Zacken(x, y, 24, 16, 9, 0.35f));
        using (SolidBrush b = new SolidBrush(Color.FromArgb(42, 126, 72))) g.FillPolygon(b, Zacken(x, y, 16, 10, 9, 0.1f));
        using (SolidBrush b = new SolidBrush(Color.FromArgb(62, 148, 88))) g.FillPolygon(b, Zacken(x, y, 8, 5, 9, 0.5f));
        // etwas Schnee auf den Zweigspitzen
        using (SolidBrush b = new SolidBrush(Color.FromArgb(220, 248, 251, 255)))
            for (int i = 0; i < 9; i++)
            {
                double a = i * Math.PI * 2 / 9;
                g.FillEllipse(b, x + (float)Math.Cos(a) * 25 - 2, y + (float)Math.Sin(a) * 25 - 2, 4, 4);
            }
        // Kugeln
        Color[] kugeln = { Color.FromArgb(220, 30, 40), Color.FromArgb(240, 190, 40), Color.FromArgb(225, 230, 240), Color.FromArgb(40, 110, 220) };
        for (int i = 0; i < 16; i++)
        {
            double a = r.NextDouble() * Math.PI * 2, d = 7 + r.NextDouble() * 16;
            float kx = x + (float)(Math.Cos(a) * d), ky = y + (float)(Math.Sin(a) * d);
            using (SolidBrush b = new SolidBrush(kugeln[i % kugeln.Length])) g.FillEllipse(b, kx - 2, ky - 2, 4, 4);
            g.FillEllipse(Brushes.White, kx - 1.2f, ky - 1.2f, 1.2f, 1.2f);
        }
        // Lichterkette als Spirale von der Spitze nach aussen
        for (int i = 0; i <= 44; i++)
        {
            double t = i / 44.0, a = t * Math.PI * 2 * 3.2;
            float rr = (float)(5 + t * 20);
            Licht(x + (float)Math.Cos(a) * rr, y + (float)Math.Sin(a) * rr, i % 3 == 0 ? Color.FromArgb(255, 250, 220) : WARM, i % 2, 0.9f);
        }
        // Stern auf der Spitze
        Licht(x, y, Color.FromArgb(255, 220, 90), 2, 3.2f);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(255, 206, 40))) g.FillPolygon(b, Zacken(x, y, 7, 3, 5, -Math.PI / 2));
        using (Pen p = new Pen(Color.FromArgb(190, 140, 20), 0.8f)) g.DrawPolygon(p, Zacken(x, y, 7, 3, 5, -Math.PI / 2));
    }

    static PointF[] Zacken(float x, float y, float ra, float ri, int n, double dreh)
    {
        return Zacken(x, y, ra, ri, n, (float)dreh);
    }

    // Kirche von oben: Kirchenschiff mit Querschiff, Turm mit Kreuz, warmes Licht am Portal
    void Kirche(Graphics g, float x, float y)
    {
        WSchatten(g, x, y + 2, 28, 58, 0, 70);
        WSchatten(g, x, y + 8, 46, 16, 0, 70);
        WSchatten(g, x, y - 38, 18, 18, 0, 70);
        Color schiefer = Color.FromArgb(78, 84, 100), schnee = Color.FromArgb(246, 249, 255), schatten = Color.FromArgb(212, 222, 242);
        using (SolidBrush b = new SolidBrush(schiefer)) { g.FillRectangle(b, x - 14, y - 27, 28, 58); g.FillRectangle(b, x - 23, y, 46, 16); }
        using (SolidBrush b = new SolidBrush(schnee)) { g.FillRectangle(b, x - 12.5f, y - 26, 12.5f, 56); g.FillRectangle(b, x - 21.5f, y + 1.5f, 43, 6.5f); }
        using (SolidBrush b = new SolidBrush(schatten)) { g.FillRectangle(b, x, y - 26, 12.5f, 56); g.FillRectangle(b, x - 21.5f, y + 8, 43, 6.5f); }
        using (Pen p = new Pen(Color.FromArgb(176, 188, 214), 1f)) { g.DrawLine(p, x, y - 26, x, y + 30); g.DrawLine(p, x - 21, y + 8, x + 21, y + 8); }
        using (Pen p = new Pen(Color.FromArgb(60, 64, 78), 1f)) { g.DrawRectangle(p, x - 14, y - 27, 28, 58); g.DrawRectangle(p, x - 23, y, 46, 16); }
        // Turm: Pyramidendach mit Schnee
        RectangleF t = new RectangleF(x - 9, y - 47, 18, 18);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(150, 140, 128))) g.FillRectangle(b, t);
        using (SolidBrush b = new SolidBrush(schnee))
        {
            g.FillPolygon(b, new PointF[] { P(t.Left + 1.5f, t.Top + 1.5f), P(x, y - 38), P(t.Left + 1.5f, t.Bottom - 1.5f) });
            g.FillPolygon(b, new PointF[] { P(t.Left + 1.5f, t.Top + 1.5f), P(x, y - 38), P(t.Right - 1.5f, t.Top + 1.5f) });
        }
        using (SolidBrush b = new SolidBrush(schatten))
        {
            g.FillPolygon(b, new PointF[] { P(t.Right - 1.5f, t.Top + 1.5f), P(x, y - 38), P(t.Right - 1.5f, t.Bottom - 1.5f) });
            g.FillPolygon(b, new PointF[] { P(t.Left + 1.5f, t.Bottom - 1.5f), P(x, y - 38), P(t.Right - 1.5f, t.Bottom - 1.5f) });
        }
        using (Pen p = new Pen(Color.FromArgb(96, 90, 84), 1f))
        {
            g.DrawRectangle(p, t.X, t.Y, t.Width, t.Height);
            g.DrawLine(p, t.Left, t.Top, t.Right, t.Bottom); g.DrawLine(p, t.Right, t.Top, t.Left, t.Bottom);
        }
        using (Pen p = new Pen(Color.FromArgb(220, 176, 40), 1.6f)) { g.DrawLine(p, x, y - 43, x, y - 33); g.DrawLine(p, x - 3, y - 40, x + 3, y - 40); }
        // Portal mit Licht und Weg
        schein.Add(new float[] { x, y + 36, 26, 16, 80 });
        using (SolidBrush b = new SolidBrush(Color.FromArgb(190, 182, 176))) g.FillRectangle(b, x - 4, y + 31, 8, 20);
        Licht(x - 6, y + 34, WARM, 2, 1.4f);
        Licht(x + 6, y + 34, WARM, 2, 1.4f);
        // bunte Kirchenfenster leuchten in den Abend
        Color[] glas = { Color.FromArgb(255, 90, 80), Color.FromArgb(90, 160, 255), Color.FromArgb(255, 214, 90) };
        int k = 0;
        for (float wy = y - 20; wy <= y + 26; wy += 7.5f)
        {
            if (wy > y - 2 && wy < y + 18) continue;              // dort sitzt das Querschiff
            Licht(x - 14.5f, wy, glas[k % 3], 2, 0.7f); Licht(x + 14.5f, wy, glas[(k + 1) % 3], 2, 0.7f); k++;
        }
        Licht(x - 23.5f, y + 8, glas[0], 2, 0.8f); Licht(x + 23.5f, y + 8, glas[1], 2, 0.8f);
    }

    // Karussell neben dem Markt: bunte Segmente, Lichter am Rand
    void Karussell(Graphics g, float x, float y)
    {
        using (SolidBrush s = new SolidBrush(Color.FromArgb(70, 50, 64, 110))) g.FillEllipse(s, x - 15, y - 13, 32, 32);
        Color[] f = { Color.FromArgb(220, 40, 50), Color.FromArgb(250, 248, 240), Color.FromArgb(40, 120, 210), Color.FromArgb(250, 248, 240) };
        for (int k = 0; k < 12; k++)
            using (SolidBrush b = new SolidBrush(f[k % 4])) g.FillPie(b, x - 16, y - 16, 32, 32, k * 30, 30);
        using (Pen p = new Pen(Color.FromArgb(200, 160, 40), 1.4f)) g.DrawEllipse(p, x - 16, y - 16, 32, 32);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(230, 186, 50))) g.FillEllipse(b, x - 4, y - 4, 8, 8);
        for (int k = 0; k < 16; k++)
        {
            double a = k * Math.PI / 8;
            Licht(x + (float)Math.Cos(a) * 16, y + (float)Math.Sin(a) * 16, k % 2 == 0 ? WARM : Color.FromArgb(255, 120, 200), k % 2, 0.8f);
        }
    }

    static void Schneemann(Graphics g, float x, float y)
    {
        using (SolidBrush s = new SolidBrush(Color.FromArgb(60, 50, 64, 110))) g.FillEllipse(s, x - 6, y + 2, 16, 8);
        using (SolidBrush w = new SolidBrush(Color.FromArgb(252, 253, 255)))
        using (Pen p = new Pen(Color.FromArgb(170, 182, 206), 1f))
        {
            g.FillEllipse(w, x - 7, y - 6, 14, 13); g.DrawEllipse(p, x - 7, y - 6, 14, 13);
            g.FillEllipse(w, x - 5, y - 13, 10, 9); g.DrawEllipse(p, x - 5, y - 13, 10, 9);
            g.FillEllipse(w, x - 3.6f, y - 19, 7.2f, 7); g.DrawEllipse(p, x - 3.6f, y - 19, 7.2f, 7);
        }
        using (SolidBrush b = new SolidBrush(Color.FromArgb(30, 30, 36)))
        {
            g.FillRectangle(b, x - 4.5f, y - 19.5f, 9, 1.6f);
            g.FillRectangle(b, x - 2.8f, y - 24, 5.6f, 4.8f);
            g.FillEllipse(b, x - 0.8f, y - 11, 1.6f, 1.6f);
            g.FillEllipse(b, x - 0.8f, y - 8, 1.6f, 1.6f);
        }
        using (Pen p = new Pen(Color.FromArgb(200, 40, 40), 1.8f)) g.DrawLine(p, x - 3.8f, y - 12.6f, x + 3.8f, y - 12.6f);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(240, 130, 30))) g.FillPolygon(b, new PointF[] { P(x + 2, y - 16.5f), P(x + 7, y - 15.6f), P(x + 2, y - 14.8f) });
    }

    // Haus von oben: verschneites Satteldach, Ziegel an der Traufe, Kamin, Lichterkette zur Strasse
    void WinterHaus(Graphics g, Random r, float x, float y, float w, float h, float grad, Color dach, float seite, bool kette, List<PointF> kamine)
    {
        // Licht aus den Fenstern auf den Schnee vor dem Haus
        PointF vor = Welt(x, y, grad, 0, seite * (h / 2 + 4));
        schein.Add(new float[] { vor.X, vor.Y, w, 10, 52 });
        WSchatten(g, x, y, w, h, grad, 70);
        GraphicsState s = g.Save();
        g.TranslateTransform(x, y);
        g.RotateTransform(grad);
        using (SolidBrush b = new SolidBrush(dach)) g.FillRectangle(b, -w / 2, -h / 2, w, h);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(246, 249, 255))) g.FillRectangle(b, -w / 2 + 1.5f, -h / 2 + 1.5f, w - 3, h / 2 - 1.5f);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(210, 220, 240))) g.FillRectangle(b, -w / 2 + 1.5f, 0, w - 3, h / 2 - 1.5f);
        using (Pen p = new Pen(Color.FromArgb(180, 192, 218), 1f)) g.DrawLine(p, -w / 2 + 1.5f, 0, w / 2 - 1.5f, 0);
        using (Pen p = new Pen(ControlPaint.Dark(dach, 0.2f), 1f)) g.DrawRectangle(p, -w / 2, -h / 2, w, h);
        // Kamin mit Schneehaube
        float kx = r.Next((int)(-w / 2 + 3), (int)(w / 2 - 6)), ky = r.Next(2) == 0 ? -h / 2 + 3 : 1.5f;
        using (SolidBrush b = new SolidBrush(Color.FromArgb(128, 60, 46))) g.FillRectangle(b, kx, ky, 4.5f, 4.5f);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(250, 252, 255))) g.FillRectangle(b, kx + 1, ky + 1, 2.5f, 2.5f);
        g.Restore(s);
        kamine.Add(Welt(x, y, grad, kx + 2, ky + 2));
        if (!kette) return;
        // Lichterkette entlang der Traufe auf der Strassenseite
        int n = (int)(w / 4.2f);
        int start = r.Next(5);
        for (int i = 0; i <= n; i++)
        {
            PointF l = Welt(x, y, grad, -w / 2 + 1.5f + (w - 3) * i / n, seite * (h / 2 - 0.5f));
            Licht(l.X, l.Y, LichtFarben[(start + i) % LichtFarben.Length], (start + i) % 2, 0.85f);
        }
    }

    // verschneite Tanne von oben
    static void Tanne(Graphics g, float x, float y, float rad, float dreh)
    {
        using (SolidBrush s = new SolidBrush(Color.FromArgb(64, 40, 54, 100))) g.FillPolygon(s, Zacken(x + 3, y + 3, rad, rad * 0.62f, 8, dreh));
        using (SolidBrush b = new SolidBrush(Color.FromArgb(24, 74, 50))) g.FillPolygon(b, Zacken(x, y, rad, rad * 0.62f, 8, dreh));
        using (SolidBrush b = new SolidBrush(Color.FromArgb(36, 96, 62))) g.FillPolygon(b, Zacken(x, y, rad * 0.66f, rad * 0.4f, 8, dreh + 0.39f));
        using (SolidBrush b = new SolidBrush(Color.FromArgb(236, 242, 252)))
        {
            for (int k = 0; k < 8; k += 2)
            {
                double a = dreh + k * Math.PI / 4;
                float sx = x + (float)Math.Cos(a) * rad * 0.62f, sy = y + (float)Math.Sin(a) * rad * 0.62f;
                g.FillEllipse(b, sx - rad * 0.17f, sy - rad * 0.17f, rad * 0.34f, rad * 0.34f);
            }
            g.FillEllipse(b, x - rad * 0.2f, y - rad * 0.2f, rad * 0.4f, rad * 0.4f);
        }
    }

    // Deko ueber der Strasse: Laternen am Rand und Lichterketten quer ueber die Fahrbahn
    void ZeichneWinterDeko(Graphics g)
    {
        // Kufenspuren auf der festgefahrenen Schneedecke
        using (Pen p = new Pen(Color.FromArgb(70, 230, 236, 248), 1.3f))
            foreach (float d in new float[] { -0.62f, -0.36f, 0.36f, 0.62f })
                g.DrawPolygon(p, Versetzt(d * HALB));
        Random r = new Random(3);
        using (SolidBrush b1 = new SolidBrush(Color.FromArgb(150, 160, 178)))
        using (SolidBrush b2 = new SolidBrush(Color.FromArgb(104, 112, 130)))
            for (int i = 0; i < 900; i++)
            {
                int k = r.Next(N);
                float q = (float)(r.NextDouble() * 2 - 1) * (HALB - 2);
                float x = Pts[k].X - (float)Math.Sin(Richtung[k]) * q, y = Pts[k].Y + (float)Math.Cos(Richtung[k]) * q;
                g.FillRectangle(i % 2 == 0 ? b1 : b2, x, y, 1.6f, 1.6f);
            }
        // Laternen abwechselnd links und rechts
        using (SolidBrush mast = new SolidBrush(Color.FromArgb(40, 40, 48)))
            for (int i = 6; i < N; i += 11)
            {
                float seite = (i / 11) % 2 == 0 ? 1f : -1f;
                float o = HALB + 15;
                float x = Pts[i].X - (float)Math.Sin(Richtung[i]) * o * seite, y = Pts[i].Y + (float)Math.Cos(Richtung[i]) * o * seite;
                if (Math.Sqrt(MinAbstand2(x, y)) < HALB + 12) continue;
                float ex = (x - SEE.X) / (SEE_RX + 6), ey = (y - SEE.Y) / (SEE_RY + 6);
                if (ex * ex + ey * ey < 1) continue;             // nicht aufs Eis
                g.FillEllipse(mast, x - 2, y - 2, 4, 4);
                Licht(x, y, WARM, 2, 1.7f);
            }
        // Lichterketten quer ueber die Strasse
        int[] stellen = { N / 9, N * 2 / 7, N * 3 / 7, N * 4 / 7, N * 5 / 7, N * 6 / 7 };
        int start = 0;
        using (Pen draht = new Pen(Color.FromArgb(120, 40, 40, 50), 0.8f))
        using (SolidBrush mast = new SolidBrush(Color.FromArgb(70, 54, 40)))
            foreach (int i in stellen)
            {
                float o = HALB + 9;
                float nx = -(float)Math.Sin(Richtung[i]) * o, ny = (float)Math.Cos(Richtung[i]) * o;
                PointF a = P(Pts[i].X - nx, Pts[i].Y - ny), e = P(Pts[i].X + nx, Pts[i].Y + ny);
                g.DrawLine(draht, a, e);
                g.FillEllipse(mast, a.X - 2.2f, a.Y - 2.2f, 4.4f, 4.4f);
                g.FillEllipse(mast, e.X - 2.2f, e.Y - 2.2f, 4.4f, 4.4f);
                Kette(a, e, 5.5f, start);
                start += 3;
            }
    }

    // Streckenverlauf seitlich versetzt (fuer die Kufenspuren)
    PointF[] Versetzt(float d)
    {
        PointF[] p = new PointF[N];
        for (int i = 0; i < N; i++)
            p[i] = new PointF(Pts[i].X - (float)Math.Sin(Richtung[i]) * d, Pts[i].Y + (float)Math.Cos(Richtung[i]) * d);
        return p;
    }

    // Abendstimmung ueber das ganze Dorf legen, danach leuchten Fenster und Laternen
    void Abenddaemmerung(Graphics g)
    {
        using (SolidBrush b = new SolidBrush(Color.FromArgb(78, 18, 26, 74))) g.FillRectangle(b, 0, HUD, B, H - HUD);
        foreach (float[] l in schein)
            using (SolidBrush b = new SolidBrush(Color.FromArgb((int)l[4], 255, 196, 104))) g.FillEllipse(b, l[0] - l[2] / 2, l[1] - l[3] / 2, l[2], l[3]);
        // Laternen werfen einen Lichtkegel auf die Strasse
        foreach (float[] l in lichter)
            if (l[5] == 2 && l[6] >= 1.6f)
                using (SolidBrush b = new SolidBrush(Color.FromArgb(34, 255, 214, 140))) g.FillEllipse(b, l[0] - 16, l[1] - 16, 32, 32);
    }

    // alle Lichter in ein Bild: Gruppe 0 oder 1 leuchtet, die andere ist gedimmt
    void ZeichneLichter(Graphics g, int phase)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        foreach (float[] l in lichter)
        {
            Color c = Color.FromArgb((int)l[2], (int)l[3], (int)l[4]);
            float gr = l[6];
            bool an = l[5] == 2 || (int)l[5] == phase;
            if (an)
            {
                using (SolidBrush b = new SolidBrush(Color.FromArgb(48, c))) g.FillEllipse(b, l[0] - 4.2f * gr, l[1] - 4.2f * gr, 8.4f * gr, 8.4f * gr);
                using (SolidBrush b = new SolidBrush(Color.FromArgb(110, c))) g.FillEllipse(b, l[0] - 2.4f * gr, l[1] - 2.4f * gr, 4.8f * gr, 4.8f * gr);
                Color k = Color.FromArgb(255, Math.Min(255, c.R + 70), Math.Min(255, c.G + 70), Math.Min(255, c.B + 70));
                using (SolidBrush b = new SolidBrush(k)) g.FillEllipse(b, l[0] - 1.3f * gr, l[1] - 1.3f * gr, 2.6f * gr, 2.6f * gr);
            }
            else
                using (SolidBrush b = new SolidBrush(Color.FromArgb(255, c.R * 2 / 5, c.G * 2 / 5, c.B * 2 / 5))) g.FillEllipse(b, l[0] - 1.1f * gr, l[1] - 1.1f * gr, 2.2f * gr, 2.2f * gr);
        }
    }

    // Schneefall und Schneespray der Kufen
    void Wetter(float dt)
    {
        if (flocken.Count == 0)
            for (int i = 0; i < 170; i++)
            {
                float gr = 1.2f + (float)zufall.NextDouble() * 1.9f;
                flocken.Add(new float[] { zufall.Next(B), zufall.Next(HUD, H), 14f + gr * 12f, gr, (float)(zufall.NextDouble() * 6.28) });
            }
        double t = Netz.Uhr();
        foreach (float[] f in flocken)
        {
            f[1] += f[2] * dt;
            f[0] += ((float)Math.Sin(t * 1.1 + f[4]) * 10f + 6f) * dt;
            if (f[1] > H + 4) { f[1] = HUD - 4; f[0] = zufall.Next(B); }
            if (f[0] > B + 4) f[0] = -4;
        }
        for (int i = spray.Count - 1; i >= 0; i--)
        {
            float[] p = spray[i];
            p[4] += dt;
            if (p[4] > 0.5f) { spray.RemoveAt(i); continue; }
            p[0] += p[2] * dt; p[1] += p[3] * dt;
            p[2] *= 1f - 3f * dt; p[3] *= 1f - 3f * dt;
        }
        if (Pause) return;
        List<RennAuto> alle = new List<RennAuto>(Autos);
        alle.AddRange(Fern);
        foreach (RennAuto a in alle)
        {
            float v = Math.Abs(a.Tempo);
            if (v < 40f || zufall.NextDouble() > v / 230f || spray.Count > 300) continue;
            float c = (float)Math.Cos(a.Winkel), s = (float)Math.Sin(a.Winkel);
            for (int seite = -1; seite <= 1; seite += 2)
            {
                float lx = -16f, ly = 6.2f * seite;
                float x = a.X + lx * c - ly * s, y = a.Y + lx * s + ly * c;
                float streu = (float)(zufall.NextDouble() - 0.5) * 50f, quer = seite * (12f + (float)zufall.NextDouble() * 20f);
                float vx = -c * v * 0.25f + streu * c - quer * s;
                float vy = -s * v * 0.25f + streu * s + quer * c;
                spray.Add(new float[] { x, y, vx, vy, 0f });
            }
        }
    }

    void ZeichneSpray(Graphics g)
    {
        using (SolidBrush b = new SolidBrush(Color.White))
            foreach (float[] p in spray)
            {
                float t = p[4] / 0.5f, rr = 1.2f + t * 2.6f;
                b.Color = Color.FromArgb((int)(200 * (1 - t)), 248, 251, 255);
                g.FillEllipse(b, p[0] - rr, p[1] - rr, rr * 2, rr * 2);
            }
    }

    void ZeichneSchneefall(Graphics g)
    {
        using (SolidBrush b = new SolidBrush(Color.FromArgb(215, 255, 255, 255)))
        using (SolidBrush k = new SolidBrush(Color.FromArgb(150, 255, 255, 255)))
            foreach (float[] f in flocken)
                g.FillEllipse(f[3] > 2.2f ? b : k, f[0] - f[3] / 2, f[1] - f[3] / 2, f[3], f[3]);
    }

    // Weihnachtsschlitten mit Rentier statt Rennauto
    void ZeichneSchlitten(Graphics g, RennAuto a)
    {
        GraphicsState st = g.Save();
        g.TranslateTransform(a.X, a.Y);
        g.RotateTransform(a.Winkel * 57.29578f);
        Color c = a.Farbe, dunkel = ControlPaint.Dark(a.Farbe, 0.15f);
        using (SolidBrush s = new SolidBrush(Color.FromArgb(70, 10, 16, 40)))
        {
            g.FillRectangle(s, -14, -4, 17, 13);
            g.FillEllipse(s, 4, -1.5f, 15, 8);
        }
        // Rentier mit roter Nase und Geweih, Beine im Galopp
        float lauf = (float)Math.Sin(Netz.Uhr() * 16 + a.X * 0.05) * Math.Min(1f, Math.Abs(a.Tempo) / 60f) * 1.6f;
        using (SolidBrush huf = new SolidBrush(Color.FromArgb(70, 44, 26)))
        {
            g.FillEllipse(huf, 4.5f + lauf, -4.6f, 3, 2.4f); g.FillEllipse(huf, 4.5f - lauf, 2.2f, 3, 2.4f);
            g.FillEllipse(huf, 10.5f - lauf, -4.6f, 3, 2.4f); g.FillEllipse(huf, 10.5f + lauf, 2.2f, 3, 2.4f);
        }
        using (SolidBrush fell = new SolidBrush(Color.FromArgb(150, 98, 56)))
        {
            g.FillEllipse(fell, 3.5f, -3.4f, 11, 6.8f);
            g.FillEllipse(fell, 12.5f, -2.3f, 6, 4.6f);
        }
        using (SolidBrush rueck = new SolidBrush(Color.FromArgb(116, 74, 42))) g.FillEllipse(rueck, 5, -1.6f, 8, 3.2f);
        using (SolidBrush maul = new SolidBrush(Color.FromArgb(206, 172, 130))) g.FillEllipse(maul, 16.2f, -1.5f, 3.4f, 3);
        using (Pen geweih = new Pen(Color.FromArgb(92, 62, 34), 1.1f))
            for (int sg = -1; sg <= 1; sg += 2)
            {
                g.DrawLine(geweih, 14, 1.2f * sg, 12, 4.6f * sg);
                g.DrawLine(geweih, 12, 4.6f * sg, 9.5f, 5.8f * sg);
                g.DrawLine(geweih, 12.6f, 3.6f * sg, 14.6f, 5.6f * sg);
            }
        using (SolidBrush b = new SolidBrush(Color.FromArgb(90, 255, 40, 40))) g.FillEllipse(b, 17.5f, -2.6f, 5.2f, 5.2f);
        using (SolidBrush b = new SolidBrush(Color.FromArgb(235, 30, 30))) g.FillEllipse(b, 18.7f, -1.4f, 2.8f, 2.8f);
        // Zuegel
        using (Pen z = new Pen(Color.FromArgb(90, 56, 30), 0.9f)) { g.DrawLine(z, 0, -2.6f, 6, -1.8f); g.DrawLine(z, 0, 2.6f, 6, 1.8f); }
        // Kufen mit Schwung vorne (dunkle Bronze, damit die Fahrerfarbe gut erkennbar bleibt)
        using (Pen k = new Pen(Color.FromArgb(120, 86, 40), 1.3f))
            for (int sg = -1; sg <= 1; sg += 2)
            {
                g.DrawLine(k, -16, 6.4f * sg, -2, 6.4f * sg);
                g.DrawBezier(k, -2, 6.4f * sg, 1.2f, 6.4f * sg, 2.8f, 4.8f * sg, 0.8f, 3.6f * sg);
            }
        // Schlittenkasten in der Fahrerfarbe
        PointF[] kasten = { P(-16, -5.6f), P(-4, -5.6f), P(-0.4f, -4.4f), P(1.8f, -2), P(1.8f, 2), P(-0.4f, 4.4f), P(-4, 5.6f), P(-16, 5.6f) };
        using (SolidBrush k = new SolidBrush(c)) g.FillPolygon(k, kasten);
        using (SolidBrush d = new SolidBrush(dunkel)) g.FillRectangle(d, -16, -5.6f, 3.2f, 11.2f);
        using (Pen p = new Pen(ControlPaint.Dark(a.Farbe, 0.45f), 0.8f)) g.DrawPolygon(p, kasten);
        using (Pen p = new Pen(Color.FromArgb(170, 255, 226, 120), 0.7f)) g.DrawLine(p, -12, -4.4f, -3, -4.4f);
        // ein Geschenk hinten
        using (SolidBrush b = new SolidBrush(Color.FromArgb(250, 250, 250))) g.FillRectangle(b, -12.4f, 0.6f, 3.6f, 3.4f);
        using (Pen p = new Pen(Color.FromArgb(220, 30, 40), 0.9f)) { g.DrawLine(p, -10.6f, 0.6f, -10.6f, 4); g.DrawLine(p, -12.4f, 2.3f, -8.8f, 2.3f); }
        // Fahrer mit Weihnachtsmuetze
        g.FillEllipse(Brushes.White, -6.4f, -2.6f, 5.2f, 5.2f);
        using (SolidBrush m = new SolidBrush(Color.FromArgb(214, 26, 34))) g.FillEllipse(m, -5.6f, -1.8f, 3.6f, 3.6f);
        using (Pen p = new Pen(Color.FromArgb(214, 26, 34), 1.4f)) g.DrawLine(p, -3.8f, 0, -7.2f, -1.4f);
        g.FillEllipse(Brushes.White, -8.6f, -2.6f, 2.4f, 2.4f);
        g.Restore(st);
    }

    // ================= Rennen =================
    RennAuto NeuesAuto(string name, Color farbe, bool spieler, int platz)
    {
        RennAuto a = new RennAuto();
        a.Name = name; a.Farbe = farbe; a.Spieler = spieler;
        float x, y, w; int idx;
        StartPlatz(platz, out x, out y, out w, out idx);
        a.X = x; a.Y = y; a.Winkel = w; a.Idx = idx;
        a.Fortschritt = idx - N;
        return a;
    }

    // Einzelrennen gegen drei Computergegner
    public void NeuesRennen()
    {
        if (Fahrschule) { Fahrschule = false; if (StreckeNr != fsWunsch) WaehleStrecke(fsWunsch); }
        OffenesProtokoll();
        Modus = 0;
        RennId = 0;
        Netz.ImRennen = false;
        Netz.SetzeEigene(null);
        Fern.Clear();
        fahrer.Clear();
        Autos.Clear();
        ZielListe.Clear();
        for (int i = 0; i < 4; i++)
        {
            bool sp = (i == 3);
            RennAuto a = NeuesAuto(sp ? Ich : (Winter ? WinterNamen[i] : Namen[i]), sp ? SpielerFarbe : Farben[i], sp, i);
            if (sp) { a.MaxTempo = VMAX; a.Beschl = 170f; a.Kurve = 1f; }
            else
            {
                a.MaxTempo = VMAX * KiTempo[i] * KiFaktor;
                a.Beschl = 150f;
                a.Kurve = Math.Min(1f, KiTempo[i] * KiFaktor);
                a.Versatz = (i % 2 == 0) ? -HALB * 0.2f : HALB * 0.2f;
            }
            Autos.Add(a);
        }
        Spieler = Autos[3];
        Zustand = 0;
        Pause = false;
        Zeit = 0;
        CountdownStart = 0;
        protokolliert = false;
    }

    // Mehrspieler: eigenes Rennen ausschreiben (Start in 15 Sekunden)
    public void Ausschreiben()
    {
        if (!Netz.Ok) { Melde("Mehrspieler-Ordner nicht erreichbar"); return; }
        Einladung offen = OffeneEinladung();
        if (offen != null && offen.Strecke >= 0 && offen.Strecke < Strecken.Length) { StarteMehrspieler(offen); Melde(offen.Host + " hat schon ein Rennen ausgeschrieben \u2013 du f\u00e4hrst mit"); return; }
        Einladung e = new Einladung();
        e.RennId = DateTime.UtcNow.Ticks;
        e.Strecke = StreckeNr;
        e.Runden = RundenZiel;
        e.StartTicks = DateTime.UtcNow.AddSeconds(15).Ticks;
        e.Host = Ich;
        Netz.Ausschreiben(e);
        StarteMehrspieler(e);
    }

    // Mehrspieler: bei der aktuellen Einladung mitfahren
    public void Mitfahren()
    {
        Einladung e = OffeneEinladung();
        if (e == null) { Melde("Gerade wird kein Rennen ausgeschrieben"); return; }
        if (e.Strecke < 0 || e.Strecke >= Strecken.Length) { Melde("Unbekannte Strecke \u2013 bitte die neueste Mini-Rennen.bat verwenden"); return; }
        StarteMehrspieler(e);
    }

    // Einladung, die noch nicht gestartet ist und bei der ich noch nicht dabei bin
    public Einladung OffeneEinladung()
    {
        Einladung e = Netz.AktuelleEinladung();
        if (e == null || e.RennId == RennId) return null;
        if (e.StartTicks <= DateTime.UtcNow.Ticks) return null;
        return e;
    }

    void StarteMehrspieler(Einladung e)
    {
        Fahrschule = false;
        OffenesProtokoll();
        if (e.Strecke != StreckeNr) WaehleStrecke(e.Strecke);
        RundenZiel = Math.Max(1, e.Runden);
        Modus = 1;
        Netz.ImRennen = true;
        RennId = e.RennId;
        StartTicks = e.StartTicks;
        Autos.Clear();
        ZielListe.Clear();
        Fern.Clear();
        fahrer.Clear();
        Spieler = NeuesAuto(Ich, SpielerFarbe, true, 0);
        Spieler.MaxTempo = VMAX; Spieler.Beschl = 170f; Spieler.Kurve = 1f;
        Autos.Add(Spieler);
        Zustand = 0;
        Pause = false;
        protokolliert = false;
        Gas = Bremse = Links = Rechts = false;
    }

    // alle Teilnehmer des Mehrspieler-Rennens, alphabetisch (bestimmt Startplatz und Farbe)
    List<string> Teilnehmer()
    {
        List<string> l = new List<string>();
        l.Add(Ich);
        foreach (RennAuto a in Fern) if (!l.Contains(a.Name)) l.Add(a.Name);
        l.Sort(StringComparer.OrdinalIgnoreCase);
        return l;
    }

    void SendeEigene()
    {
        RennAuto a = Spieler;
        Netz.SetzeEigene(string.Join("|", new string[] {
            Netz.VERSION, RennId.ToString(INV), Ich, Netz.Uhr().ToString("0.0000", INV),
            a.X.ToString("0.00", INV), a.Y.ToString("0.00", INV), a.Winkel.ToString("0.0000", INV), a.Tempo.ToString("0.0", INV),
            a.Fortschritt.ToString(INV), a.Runden.ToString(INV), a.ImZiel ? "1" : "0",
            a.ZielZeit.ToString("0.000", INV), a.BesteRunde.ToString("0.000", INV) }));
    }

    // Autos der anderen Spieler: Proben puffern und mit kleiner Verzoegerung fluessig dazwischen interpolieren
    void AktualisiereFern(float dt)
    {
        double jetzt = Netz.Uhr();
        foreach (Probe p in Netz.HoleProben())
        {
            FernFahrer f;
            bool bekannt = fahrer.TryGetValue(p.Name, out f);
            if (p.RennId != RennId) { if (bekannt) fahrer.Remove(p.Name); continue; }   // anderes Rennen / ausgestiegen
            if (!bekannt)
            {
                f = new FernFahrer();
                f.Name = p.Name; f.Auto.Name = p.Name; f.Auto.Fern = true;
                f.Versatz = p.Empfang - p.T;
                fahrer[p.Name] = f;
            }
            List<Probe> l = f.Proben;
            if (l.Count > 0 && p.T < l[l.Count - 1].T - 5) { l.Clear(); f.Versatz = p.Empfang - p.T; }   // Rechner des Mitspielers neu gestartet
            if (l.Count > 0 && p.T <= l[l.Count - 1].T) continue;
            // Versatz der Uhren = kleinste Laufzeit; alles darueber ist Schwankung (Netz, Dateiserver)
            double d = p.Empfang - p.T;
            f.Versatz = Math.Min(d, f.Versatz + 0.0005);
            // Puffer so gross, dass 90 % der Proben rechtzeitig da sind; seltene Ausreisser werden kurz hochgerechnet
            f.Spaet.Add(d - f.Versatz);
            if (f.Spaet.Count > 80) f.Spaet.RemoveAt(0);
            List<double> sortiert = new List<double>(f.Spaet);
            sortiert.Sort();
            f.Schwankung = sortiert[(int)(sortiert.Count * 0.9)];
            l.Add(p);
            f.LetzterEmpfang = p.Empfang;
        }

        List<string> weg = new List<string>();
        foreach (FernFahrer f in fahrer.Values) if (jetzt - f.LetzterEmpfang > 5.0) weg.Add(f.Name);
        foreach (string n in weg) fahrer.Remove(n);

        List<RennAuto> neu = new List<RennAuto>();
        foreach (FernFahrer f in fahrer.Values)
        {
            // Verzoegerung passt sich der gemessenen Schwankung an (weich, ohne Spruenge)
            double ziel = Math.Max(0.05, Math.Min(0.4, f.Schwankung + 0.03));
            f.Verzug += (ziel - f.Verzug) * Math.Min(1.0, dt * 1.5);
            double zeit = jetzt - f.Versatz - f.Verzug;
            Interpoliere(f, zeit);
            RennAuto a = f.Auto;
            // kleine Korrekturen (z. B. nach dem Hochrechnen) ueber ca. 0,1 s verteilen statt springen
            if (f.Angezeigt)
            {
                float px = f.AnzeigeX + (float)Math.Cos(a.Winkel) * a.Tempo * dt, py = f.AnzeigeY + (float)Math.Sin(a.Winkel) * a.Tempo * dt;
                float ex = a.X - px, ey = a.Y - py;
                if (ex * ex + ey * ey < 80 * 80)
                {
                    float k = 1f - (float)Math.Exp(-dt / 0.08);
                    a.X = px + ex * k; a.Y = py + ey * k;
                    a.Winkel = f.AnzeigeW + NormWinkel(a.Winkel - f.AnzeigeW) * Math.Min(1f, k * 2.5f);
                }
            }
            f.AnzeigeX = a.X; f.AnzeigeY = a.Y; f.AnzeigeW = a.Winkel; f.Angezeigt = true;
            Probe z = f.Proben[f.Proben.Count - 1];
            a.Fortschritt = z.Fortschritt; a.Runden = z.Runden;
            a.ImZiel = z.ImZiel; a.ZielZeit = z.ZielZeit; a.BesteRunde = z.Beste;
            while (f.Proben.Count > 3 && f.Proben[1].T < zeit - 0.5) f.Proben.RemoveAt(0);
            neu.Add(a);
        }
        Fern = neu;
        List<string> t = Teilnehmer();
        foreach (RennAuto a in Fern) a.Farbe = Farben[t.IndexOf(a.Name) % Farben.Length];
    }

    // Position zum Zeitpunkt zeit (Uhr des Mitspielers): Hermite-Kurve zwischen zwei Proben mit deren Geschwindigkeit
    static void Interpoliere(FernFahrer f, double zeit)
    {
        List<Probe> l = f.Proben;
        RennAuto a = f.Auto;
        int n = l.Count;
        Probe letzte = l[n - 1];
        if (n == 1 || zeit <= l[0].T)
        {
            Probe p = zeit <= l[0].T ? l[0] : letzte;
            a.X = p.X; a.Y = p.Y; a.Winkel = p.W; a.Tempo = p.Tempo;
            return;
        }
        if (zeit >= letzte.T)
        {
            // keine neuere Probe: kurz in Fahrtrichtung weiterrechnen
            Probe v = l[n - 2];
            double e = Math.Min(zeit - letzte.T, 0.25);
            double dreh = letzte.T > v.T ? NormWinkel(letzte.W - v.W) / (letzte.T - v.T) : 0;
            dreh = Math.Max(-4, Math.Min(4, dreh));
            double w = letzte.W + dreh * e * 0.5;
            a.X = letzte.X + (float)(Math.Cos(w) * letzte.Tempo * e);
            a.Y = letzte.Y + (float)(Math.Sin(w) * letzte.Tempo * e);
            a.Winkel = (float)(letzte.W + dreh * e);
            a.Tempo = letzte.Tempo;
            return;
        }
        int i = n - 2;
        while (i > 0 && l[i].T > zeit) i--;
        Probe p0 = l[i], p1 = l[i + 1];
        double T = p1.T - p0.T, s = (zeit - p0.T) / T;
        double dx = p1.X - p0.X, dy = p1.Y - p0.Y;
        if (dx * dx + dy * dy > 120 * 120)
        {
            Probe q = s < 0.5 ? p0 : p1;   // Sprung (z. B. neu aufgestellt): nicht durch die Landschaft gleiten
            a.X = q.X; a.Y = q.Y; a.Winkel = q.W; a.Tempo = q.Tempo;
            return;
        }
        double s2 = s * s, s3 = s2 * s;
        double h00 = 2 * s3 - 3 * s2 + 1, h10 = s3 - 2 * s2 + s, h01 = -2 * s3 + 3 * s2, h11 = s3 - s2;
        double v0x = Math.Cos(p0.W) * p0.Tempo * T, v0y = Math.Sin(p0.W) * p0.Tempo * T;
        double v1x = Math.Cos(p1.W) * p1.Tempo * T, v1y = Math.Sin(p1.W) * p1.Tempo * T;
        a.X = (float)(h00 * p0.X + h10 * v0x + h01 * p1.X + h11 * v1x);
        a.Y = (float)(h00 * p0.Y + h10 * v0y + h01 * p1.Y + h11 * v1y);
        a.Winkel = (float)(p0.W + NormWinkel(p1.W - p0.W) * s);
        a.Tempo = (float)(p0.Tempo + (p1.Tempo - p0.Tempo) * s);
    }

    public void Schritt(float dt)
    {
        if (dt > 0.05f) dt = 0.05f;
        if (dt <= 0f) return;
        if (Winter) Wetter(dt);

        if (Modus == 1)
        {
            // Mehrspieler: Uhr laeuft fuer alle gleich ab dem gemeinsamen Startzeitpunkt
            Pause = false;
            Zeit = (DateTime.UtcNow.Ticks - StartTicks) / 1e7;
            AktualisiereFern(dt);
            if (Zustand == 0)
            {
                if (Zeit < 0)
                {
                    int platz = Teilnehmer().IndexOf(Ich);
                    RennAuto neu = NeuesAuto(Ich, SpielerFarbe, true, Math.Min(7, Math.Max(0, platz)));
                    Spieler.X = neu.X; Spieler.Y = neu.Y; Spieler.Winkel = neu.Winkel; Spieler.Idx = neu.Idx; Spieler.Fortschritt = neu.Fortschritt;
                    SendeEigene();
                    return;
                }
                Zustand = 1;
                RennStart = 0;
                Spieler.RundenStart = 0;
            }
            if (Spieler.ImZiel) SteuerKI(Spieler, dt); else SteuerSpieler(Spieler, dt);
            Bewege(Spieler, dt);
            Verfolge(Spieler);
            SendeEigene();
            if (Zustand == 2 && !protokolliert)
            {
                bool alle = true;
                foreach (RennAuto a in Fern) if (!a.ImZiel) alle = false;
                if (alle || Zeit >= protokollAb) Protokolliere();
            }
            return;
        }

        if (Fahrschule) FsPruefe(dt);
        if (Pause) return;
        Zeit += dt;
        if (Zustand == 0)
        {
            if (Zeit - CountdownStart < 3.0) return;
            Zustand = 1;
            RennStart = Zeit;
            foreach (RennAuto a in Autos) a.RundenStart = Zeit;
        }
        foreach (RennAuto a in Autos)
        {
            if (a.Spieler && !AllesKI && !a.ImZiel) SteuerSpieler(a, dt);
            else SteuerKI(a, dt);
            Bewege(a, dt);
        }
        Kollisionen();
        foreach (RennAuto a in Autos) Verfolge(a);
    }

    void Begrenze(RennAuto a, float max, float dt)
    {
        if (!a.AufStrecke) max = Math.Min(max, a.MaxTempo * 0.45f);   // Gras bremst
        if (a.Tempo > max) a.Tempo = Math.Max(max, a.Tempo - 380f * dt);
    }

    void SteuerSpieler(RennAuto a, float dt)
    {
        if (Gas) a.Tempo += a.Beschl * dt;
        if (Bremse) a.Tempo -= (a.Tempo > 0 ? 330f : 110f) * dt;
        if (!Gas && !Bremse)
        {
            a.Tempo -= a.Tempo * 0.9f * dt;
            if (Math.Abs(a.Tempo) < 4f) a.Tempo = 0f;
        }
        Begrenze(a, a.MaxTempo, dt);
        if (a.Tempo < -70f) a.Tempo = -70f;
        float lenk = 0f;
        if (Links) lenk -= 1f;
        if (Rechts) lenk += 1f;
        a.Winkel += lenk * Drehrate(a.Tempo) * dt;
    }

    void SteuerKI(RennAuto a, float dt)
    {
        int vor = (int)(HALB / 5f) + (int)(Math.Abs(a.Tempo) / 35f);
        int zi = (a.Idx + vor) % N;
        float wz = Richtung[zi];
        float zx = Pts[zi].X + (float)Math.Cos(wz + Math.PI / 2) * a.Versatz;
        float zy = Pts[zi].Y + (float)Math.Sin(wz + Math.PI / 2) * a.Versatz;
        float diff = NormWinkel((float)Math.Atan2(zy - a.Y, zx - a.X) - a.Winkel);

        // festgefahren? kurz zuruecksetzen
        if (a.Rueck > 0f)
        {
            a.Rueck -= dt;
            a.Tempo -= 150f * dt;
            if (a.Tempo < -60f) a.Tempo = -60f;
            a.Winkel += (diff > 0 ? -1f : 1f) * Drehrate(a.Tempo) * dt;
            return;
        }
        if ((Math.Abs(a.Tempo) < 12f && Math.Abs(diff) > 1.0f) || Math.Abs(a.Tempo) < 5f) a.Haengt += dt;
        else a.Haengt = 0f;
        if (a.Haengt > 1.0f) { a.Rueck = 0.8f; a.Haengt = 0f; }

        float lenk = diff * 3f;
        if (lenk > 1f) lenk = 1f;
        if (lenk < -1f) lenk = -1f;
        float kurve = VMAX;
        for (int k = -3; k <= 2; k++) kurve = Math.Min(kurve, Profil[(a.Idx + k + N) % N]);
        float ziel = Math.Min(a.MaxTempo, kurve * a.Kurve);
        if (a.Abstand > HALB * 0.6f) ziel *= Math.Max(0.6f, 1f - (a.Abstand - HALB * 0.6f) / (HALB * 1.5f));
        if (a.ImZiel) ziel *= 0.55f;
        if (a.Tempo < ziel) a.Tempo += a.Beschl * dt;
        else a.Tempo = Math.Max(ziel, a.Tempo - 330f * dt);
        Begrenze(a, a.MaxTempo, dt);
        a.Winkel += lenk * Drehrate(a.Tempo) * dt;
    }

    void Bewege(RennAuto a, float dt)
    {
        a.X += (float)Math.Cos(a.Winkel) * a.Tempo * dt;
        a.Y += (float)Math.Sin(a.Winkel) * a.Tempo * dt;
        // Fensterrand = Mauer
        if (a.X < 8) { a.X = 8; a.Tempo *= -0.3f; }
        if (a.X > B - 8) { a.X = B - 8; a.Tempo *= -0.3f; }
        if (a.Y < HUD + 8) { a.Y = HUD + 8; a.Tempo *= -0.3f; }
        if (a.Y > H - 8) { a.Y = H - 8; a.Tempo *= -0.3f; }
    }

    void Kollisionen()
    {
        // Rennauto: ein Kreis; Schlitten mit Rentier: zwei Kreise hintereinander
        bool lang = Winter;
        float MIN = lang ? 14f : 18f, vers = lang ? 8f : 0f;
        int[] teile = lang ? new int[] { -1, 1 } : new int[] { 0 };
        for (int i = 0; i < Autos.Count; i++)
            for (int j = i + 1; j < Autos.Count; j++)
            {
                RennAuto a = Autos[i], b = Autos[j];
                float bremsen = 0f;
                float vax = (float)Math.Cos(a.Winkel) * a.Tempo, vay = (float)Math.Sin(a.Winkel) * a.Tempo;
                float vbx = (float)Math.Cos(b.Winkel) * b.Tempo, vby = (float)Math.Sin(b.Winkel) * b.Tempo;
                foreach (int ta in teile)
                    foreach (int tb in teile)
                    {
                        float ax = a.X + (float)Math.Cos(a.Winkel) * vers * ta, ay = a.Y + (float)Math.Sin(a.Winkel) * vers * ta;
                        float bx = b.X + (float)Math.Cos(b.Winkel) * vers * tb, by = b.Y + (float)Math.Sin(b.Winkel) * vers * tb;
                        float dx = bx - ax, dy = by - ay;
                        float d2 = dx * dx + dy * dy;
                        if (d2 >= MIN * MIN || d2 < 0.0001f) continue;
                        float d = (float)Math.Sqrt(d2);
                        float schub = (MIN - d) / 2f;
                        dx /= d; dy /= d;
                        a.X -= dx * schub; a.Y -= dy * schub;
                        b.X += dx * schub; b.Y += dy * schub;
                        // nur ein echter Aufprall kostet Tempo, Nebeneinanderfahren nicht (sonst verhaken sich zwei Fahrer)
                        float zu = -((vbx - vax) * dx + (vby - vay) * dy);
                        if (zu > 0) bremsen = Math.Max(bremsen, Math.Min(0.04f, zu / 1500f));
                    }
                if (bremsen > 0) { a.Tempo *= 1f - bremsen; b.Tempo *= 1f - bremsen; }
            }
    }

    void Verfolge(RennAuto a)
    {
        a.Abstand = (float)Math.Sqrt(MinAbstand2(a.X, a.Y));
        a.AufStrecke = a.Abstand < HALB + 5f;

        // naechsten Streckenpunkt nur in der Naehe des bisherigen suchen (keine Abkuerzungen)
        int best = a.Idx;
        float bestD = float.MaxValue;
        for (int k = -12; k <= 40; k++)
        {
            int i = ((a.Idx + k) % N + N) % N;
            float dx = Pts[i].X - a.X, dy = Pts[i].Y - a.Y;
            float d = dx * dx + dy * dy;
            if (d < bestD) { bestD = d; best = i; }
        }
        a.Verloren = Math.Sqrt(bestD) > 85.0;
        int delta = best - a.Idx;
        if (delta > N / 2) delta -= N;
        else if (delta < -N / 2) delta += N;
        // Sprung nach vorn (quer ueber Gras auf einen spaeteren Streckenteil) = Abkuerzung, zaehlt nicht
        a.Abkuerzung = delta > 12;
        if (!a.Verloren && !a.Abkuerzung)
        {
            a.Fortschritt += delta;
            a.Idx = best;
        }

        int fertig = (int)Math.Floor(a.Fortschritt / (double)N);
        if (fertig > a.Runden)
        {
            if (fertig >= 1 && !a.ImZiel)
            {
                double rz = Zeit - a.RundenStart;
                if (a.BesteRunde < 0 || rz < a.BesteRunde) a.BesteRunde = rz;
                a.LetzteRunde = rz;
                a.RundenStart = Zeit;
            }
            a.Runden = fertig;
            if (fertig >= RundenZiel && !a.ImZiel && !Fahrschule)
            {
                a.ImZiel = true;
                a.ZielZeit = Zeit - RennStart;
                ZielListe.Add(a);
                if (a.Spieler)
                {
                    Zustand = 2;
                    protokollAb = Zeit + 3.0;            // Mehrspieler: kurz auf die Zeiten der anderen warten
                    if (Modus == 0) Protokolliere();
                }
            }
        }
    }

    // Ergebnis noch nicht geschrieben? (bei Neustart oder Fenster schliessen)
    public void OffenesProtokoll()
    {
        if (Zustand == 2 && !protokolliert) Protokolliere();
    }

    void Protokolliere()
    {
        if (protokolliert) return;
        protokolliert = true;
        List<RennAuto> rang = Rangliste();
        Netz.Protokoll(string.Join(";", new string[] {
            DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", INV), StreckenName, Modus == 1 ? "Mehrspieler" : "Einzel", Ich,
            (rang.IndexOf(Spieler) + 1) + " von " + rang.Count, FormatZeit(Spieler.ZielZeit), FormatZeit(Spieler.BesteRunde) }));
    }

    public List<RennAuto> Rangliste()
    {
        List<RennAuto> alle = new List<RennAuto>(Autos);
        if (Modus == 1) alle.AddRange(Fern);
        List<RennAuto> fertig = new List<RennAuto>();
        List<RennAuto> rest = new List<RennAuto>();
        foreach (RennAuto a in alle) if (a.ImZiel) fertig.Add(a); else rest.Add(a);
        if (Modus == 0)
        {
            fertig = new List<RennAuto>(ZielListe);   // Reihenfolge des Zieleinlaufs
        }
        else fertig.Sort((p, q) => p.ZielZeit.CompareTo(q.ZielZeit));
        rest.Sort((p, q) => q.Fortschritt.CompareTo(p.Fortschritt));
        fertig.AddRange(rest);
        return fertig;
    }

    bool FalscheRichtung()
    {
        return Spieler.Tempo > 25f && Math.Abs(NormWinkel(Spieler.Winkel - Richtung[Spieler.Idx])) > 2.0f;
    }

    public static string FormatZeit(double s)
    {
        if (s < 0) return "-:--,--";
        int m = (int)(s / 60);
        return m + ":" + (s - m * 60).ToString("00.00");
    }

    static string Kurz(string s, int n) { return s.Length <= n ? s : s.Substring(0, n - 1) + "."; }

    // ================= Fahrschule (gefuehrtes Tutorial) =================
    // Allein auf dem Waldkurs, ohne Wertung und ohne Logdatei. Aufgaben erkennt das Spiel selbst,
    // danach geht es von allein weiter. Enter = weiter, Ruecktaste = zurueck, R = an den Start, Esc = beenden.
    public bool Fahrschule;
    public int FsNr;
    int fsWunsch;                       // Strecke, die nach der Fahrschule wieder geladen wird
    double fsZeit, fsBeginn, fsGeschafft = -1;
    float fsMaxKmh, fsGras;
    int fsStartFort, fsStartRunden;
    bool fsWarImGras, fsPauseGesehen, fsMenue, fsKarteOben;
    float fsKarteUnten = 80, fsKarteOberkante = 380;   // Lage der Karte (fuer Hinweise und Pause-Text)
    string fsDemoName = "Anna";
    RectangleF[] hudFeld = new RectangleF[5];
    RectangleF[] fsKnopf = new RectangleF[3];   // Zurueck, Beenden, Weiter
    Font fsTitelF = new Font("Segoe UI", 13f, FontStyle.Bold);
    Font fsTextF = new Font("Segoe UI", 9.5f);
    Font fsKnopfF = new Font("Segoe UI", 8.5f, FontStyle.Bold);

    public static readonly string[] FsTitel = {
        "WILLKOMMEN IN DER FAHRSCHULE", "GAS GEBEN", "BREMSEN", "LENKEN", "GRAS UND ABK\u00dcRZUNGEN", "EINE GANZE RUNDE",
        "PAUSE", "GEGNER", "MEHRSPIELER", "MEN\u00dc UND EINSTELLUNGEN", "BESTANDEN!" };
    public static readonly string[] FsText = {
        "In ein paar Minuten lernst du hier alles Wichtige. Du f\u00e4hrst allein auf dem Waldkurs \u2013 ohne Wertung, nichts landet in der Logdatei. Weiter geht es mit Enter oder dem Knopf unten rechts.",
        "Halte \u2191 oder W gedr\u00fcckt. Dein Tempo steht oben rechts in der Kopfzeile.",
        "Mit \u2193 oder S bremst du. Im Stand f\u00e4hrst du damit r\u00fcckw\u00e4rts \u2013 praktisch, wenn du irgendwo festh\u00e4ngst.",
        "Lenke mit \u2190 \u2192 oder A D. Je schneller du bist, desto weiter wird die Kurve \u2013 vor engen Kurven also rechtzeitig bremsen.",
        "Neben der Strecke bremst dich das Gras auf knapp die H\u00e4lfte ab. Wer quer \u00fcber die Wiese abk\u00fcrzt, bekommt das St\u00fcck nicht angerechnet.",
        "Oben stehen Runde, Zeit und deine beste Runde. Gez\u00e4hlt wird an der Start- und Ziellinie, an der du losgefahren bist.",
        "Mit P h\u00e4ltst du das Spiel an. Auch ein Rechtsklick ins Fenster oder ein Wechsel in ein anderes Programm pausiert.",
        "Im Einzelrennen fahren drei Computergegner mit \u2013 hier sind sie schon unterwegs, oben siehst du deinen Platz. Nach dem Countdown 3, 2, 1, LOS! gewinnt, wer zuerst alle Runden schafft.",
        "Per Rechtsklick \u00bb Mehrspieler \u00bb Rennen ausschreiben l\u00e4dst du alle ein, die Mini-Rennen offen haben. Bei ihnen erscheint oben eine gelbe Leiste. Gestartet wird 15 Sekunden sp\u00e4ter, f\u00fcr alle gleichzeitig.",
        "Im Men\u00fc w\u00e4hlst du eine von vier Strecken (im Weihnachtsdorf mit Rentierschlitten), die Schwierigkeit der Gegner und die Rundenzahl \u2013 w\u00e4hlst du dort etwas aus, endet die Fahrschule. Das Fenster verschiebst du an der oberen Leiste.",
        "Gl\u00fcckwunsch, du hast die Fahrschule bestanden! Mit Enter startest du ein echtes Einzelrennen. Die Fahrschule findest du jederzeit wieder mit F1 oder per Rechtsklick." };
    public static readonly string[] FsAufgabe = {
        null, "Erreiche 100 km/h.", "Bremse bis unter 20 km/h.", "Fahre bis zur gelben Markierung.",
        "Fahre kurz ins Gras und dann zur\u00fcck auf die Strecke.", "Fahre \u00fcber die Ziellinie (gelbe Markierung).",
        "Dr\u00fccke P \u2013 und danach noch einmal P.", null, "\u00dcbung: Oben l\u00e4uft eine Probe-Einladung. Dr\u00fccke M zum Mitfahren.",
        "\u00d6ffne das Men\u00fc mit einem Rechtsklick ins Fenster.", null };
    static readonly string[] FsLob = {
        "", "100 km/h \u2013 sauber!", "Gut gebremst!", "Markierung erreicht!", "Zur\u00fcck auf der Strecke!",
        "Runde geschafft! Deine Zeit steht oben bei \u201eBeste\u201c.", "Pause sitzt!", "",
        "Dabei! Im echten Rennen kommst du jetzt in den Wartebildschirm.",
        "Gefunden! Esc schlie\u00dft das Men\u00fc, P f\u00e4hrt weiter.", "" };

    public void StarteFahrschule()
    {
        int wunsch = StreckeNr;
        NeuesRennen();                                  // beendet auch ein Mehrspieler-Rennen sauber
        if (StreckeNr != 0) WaehleStrecke(0);           // Waldkurs: breit und gutmuetig
        fsWunsch = wunsch;
        Fahrschule = true;
        Autos.Clear();
        ZielListe.Clear();
        Spieler = NeuesAuto(Ich, SpielerFarbe, true, 0);
        Spieler.MaxTempo = VMAX; Spieler.Beschl = 170f; Spieler.Kurve = 1f;
        Autos.Add(Spieler);
        Zustand = 1;
        Zeit = 0; RennStart = 0; Spieler.RundenStart = 0;
        Pause = false;
        Gas = Bremse = Links = Rechts = false;
        fsDemoName = string.Equals(Ich, "Anna", StringComparison.OrdinalIgnoreCase) ? "Ben" : "Anna";
        fsKarteOben = false;
        ZeigeSchritt(0);
    }

    // beendet die Fahrschule und startet ein normales Einzelrennen auf der vorher gewaehlten Strecke
    public void BeendeFahrschule() { if (Fahrschule) NeuesRennen(); }

    public void ZeigeSchritt(int n)
    {
        if (!Fahrschule) return;
        if (n < 0) n = 0;
        if (n >= FsTitel.Length) { BeendeFahrschule(); return; }
        FsNr = n;
        fsGeschafft = -1;
        fsBeginn = fsZeit;
        fsMaxKmh = Kmh();
        fsGras = 0; fsWarImGras = false; fsPauseGesehen = false; fsMenue = false;
        fsStartFort = Spieler.Fortschritt;
        fsStartRunden = Spieler.Runden;
        // die Gegner fahren ab dem Schritt "Gegner" mit
        bool gegner = n >= 7;
        if (gegner && Autos.Count == 1) FsGegner();
        if (!gegner && Autos.Count > 1) { Autos.Clear(); Autos.Add(Spieler); }
    }

    public void FsWeiter() { ZeigeSchritt(FsNr + 1); }
    public void FsZurueck() { ZeigeSchritt(FsNr - 1); }

    // R: zurueck an den Start, der aktuelle Schritt beginnt von vorn
    public void FsAnDenStart()
    {
        RennAuto neu = NeuesAuto(Ich, SpielerFarbe, true, 0);
        neu.MaxTempo = VMAX; neu.Beschl = 170f; neu.Kurve = 1f;
        neu.RundenStart = Zeit; neu.BesteRunde = Spieler.BesteRunde; neu.LetzteRunde = Spieler.LetzteRunde;
        int i = Autos.IndexOf(Spieler);
        if (i >= 0) Autos[i] = neu; else Autos.Add(neu);
        Spieler = neu;
        Pause = false;
        ZeigeSchritt(FsNr);
    }

    public void FsTasteM() { if (FsNr == 8 && fsGeschafft < 0) fsGeschafft = fsZeit; }
    public void FsMenueOffen() { if (Fahrschule && FsNr == 9 && fsGeschafft < 0) fsMenue = true; }

    // Mausklick auf die Knoepfe der Karte
    public bool FsKlick(int x, int y)
    {
        if (!Fahrschule) return false;
        if (FsNr > 0 && fsKnopf[0].Contains(x, y)) { FsZurueck(); return true; }
        if (fsKnopf[1].Contains(x, y)) { BeendeFahrschule(); return true; }
        if (fsKnopf[2].Contains(x, y)) { FsWeiter(); return true; }
        return false;
    }

    float Kmh() { return Math.Abs(Spieler.Tempo) * 1.2f; }
    int FsStueck() { return Math.Max(20, N / 4); }               // Lenken: eine Viertelrunde
    int FsZielRunde() { return Math.Max(1, fsStartRunden + 1); }

    // drei Computergegner, eine Drittelrunde hinter dir
    void FsGegner()
    {
        for (int i = 0; i < 3; i++)
        {
            int hinten = N / 3 + i * 8;
            int idx = ((Spieler.Idx - hinten) % N + N) % N;
            float seite = ((i % 2 == 0) ? -1f : 1f) * HALB * 0.35f;
            RennAuto a = new RennAuto();
            a.Name = Winter ? WinterNamen[i] : Namen[i];
            a.Farbe = Farben[i];
            a.Winkel = Richtung[idx];
            a.X = Pts[idx].X + (float)Math.Cos(a.Winkel + Math.PI / 2) * seite;
            a.Y = Pts[idx].Y + (float)Math.Sin(a.Winkel + Math.PI / 2) * seite;
            a.Idx = idx;
            a.Fortschritt = Spieler.Fortschritt - hinten;
            a.Runden = (int)Math.Floor(a.Fortschritt / (double)N);
            a.RundenStart = Zeit;
            a.MaxTempo = VMAX * KiTempo[i] * KiFaktor;
            a.Beschl = 150f;
            a.Kurve = Math.Min(1f, KiTempo[i] * KiFaktor);
            a.Versatz = (i % 2 == 0) ? -HALB * 0.2f : HALB * 0.2f;
            a.Tempo = 80f;
            Autos.Add(a);
        }
    }

    // Fortschritt der aktuellen Aufgabe (0..1), -1 = keine Aufgabe
    float FsFortschritt()
    {
        if (FsAufgabe[FsNr] == null) return -1f;
        if (fsGeschafft >= 0) return 1f;
        float kmh = Kmh();
        switch (FsNr)
        {
            case 1: return kmh / 100f;
            case 2: return fsMaxKmh < 50f ? 0f : 1f - (kmh - 20f) / Math.Max(1f, fsMaxKmh - 20f);
            case 3: return (Spieler.Fortschritt - fsStartFort) / (float)FsStueck();
            case 4: return fsWarImGras ? 0.6f : fsGras / 0.4f * 0.5f;
            case 5: return (Spieler.Fortschritt - (FsZielRunde() - 1) * N) / (float)N;
            case 6: return fsPauseGesehen ? 0.5f : 0f;
        }
        return 0f;
    }

    // jede Spielrunde: Aufgabe pruefen, nach "geschafft" kurz warten und weiter
    void FsPruefe(float dt)
    {
        fsZeit += dt;
        if (fsGeschafft >= 0)
        {
            if (fsZeit - fsGeschafft > (FsNr == 9 ? 3.5 : 1.8)) FsWeiter();
            return;
        }
        float kmh = Kmh();
        fsMaxKmh = Math.Max(fsMaxKmh, kmh);
        bool ok = false;
        switch (FsNr)
        {
            case 1: ok = kmh >= 100f; break;
            case 2: ok = Bremse && kmh < 20f && fsMaxKmh >= 50f; break;
            case 3: ok = Spieler.Fortschritt - fsStartFort >= FsStueck(); break;
            case 4:
                if (!Pause && !Spieler.AufStrecke && Math.Abs(Spieler.Tempo) > 10f) fsGras += dt;
                if (fsGras >= 0.4f) fsWarImGras = true;
                ok = fsWarImGras && Spieler.Abstand < HALB - 4f;
                break;
            case 5: ok = Spieler.Runden >= FsZielRunde(); break;
            case 6:
                if (Pause) fsPauseGesehen = true;
                ok = fsPauseGesehen && !Pause;
                break;
            case 9: ok = fsMenue; break;
        }
        if (ok) fsGeschafft = fsZeit;
    }

    void ZeichneFahrschule(Graphics g)
    {
        double uhr = Netz.Uhr();
        bool puls = ((long)(uhr / 0.45)) % 2 == 0;
        Color gelb = Color.FromArgb(255, 200, 0), gruen = Color.FromArgb(90, 230, 110);

        // Ziel-Markierung quer ueber die Strecke
        int ziel = -1;
        if (fsGeschafft < 0 && FsNr == 3) ziel = ((fsStartFort + FsStueck()) % N + N) % N;
        if (fsGeschafft < 0 && FsNr == 5) ziel = 0;
        if (ziel >= 0)
        {
            PointF m = Pts[ziel];
            float w = Richtung[ziel] + (float)Math.PI / 2;
            float dx = (float)Math.Cos(w) * (HALB + 4), dy = (float)Math.Sin(w) * (HALB + 4);
            int a = 150 + (int)(105 * Math.Abs(Math.Sin(uhr * 4)));
            using (Pen p = new Pen(Color.FromArgb(a, 255, 200, 0), 5f)) g.DrawLine(p, m.X - dx, m.Y - dy, m.X + dx, m.Y + dy);
            foreach (int s in new int[] { -1, 1 })
            {
                g.FillEllipse(gelbB, m.X + s * dx - 6, m.Y + s * dy - 6, 12, 12);
                g.DrawEllipse(Pens.Black, m.X + s * dx - 6, m.Y + s * dy - 6, 12, 12);
            }
        }

        // Hervorhebung in der Kopfzeile
        RectangleF hf = RectangleF.Empty;
        if (FsNr == 1) hf = hudFeld[4];
        else if (FsNr == 5) hf = RectangleF.Union(RectangleF.Union(hudFeld[0], hudFeld[2]), hudFeld[3]);
        else if (FsNr == 7) hf = hudFeld[1];
        if (hf.Width > 0)
            using (Pen p = new Pen(puls ? Color.White : gelb, 2f)) g.DrawRectangle(p, hf.X, hf.Y, hf.Width, hf.Height);

        Einladung echt = OffeneEinladung();
        const int KB = 580;
        float px = (B - KB) / 2f, innen = KB - 36;
        string aufgabe = FsAufgabe[FsNr];
        string text = FsText[FsNr];
        string stand = "FAHRSCHULE \u00b7 SCHRITT " + (FsNr + 1) + " VON " + FsTitel.Length;
        string zusatz = null;
        if (fsGeschafft < 0 && FsNr == 2 && fsMaxKmh < 50f) zusatz = "Gib erst Gas (mindestens 50 km/h), dann bremsen.";
        if (fsGeschafft < 0 && FsNr == 4 && fsWarImGras) zusatz = "Gut \u2013 und jetzt zur\u00fcck auf den Asphalt.";
        if (FsAufgabe[FsNr] != null && FsNr != 8 && FsNr != 9 && fsGeschafft < 0) zusatz = (zusatz == null ? "" : zusatz + "  ") + "R = zur\u00fcck an den Start";
        string live = (echt != null && FsNr != 8) ? "Echtes Rennen ausgeschrieben \u2013 Esc beendet die Fahrschule, dann M zum Mitfahren." : null;

        float hText = g.MeasureString(text, fsTextF, (int)innen).Height;
        bool fertig = fsGeschafft >= 0;
        string zeile = aufgabe == null ? null : fertig ? "GESCHAFFT! " + FsLob[FsNr] : "\u00bb " + aufgabe;
        float hZeile = zeile == null ? 0 : g.MeasureString(zeile, fHud, (int)innen).Height;
        float h = 16 + 14 + 26 + hText + 8;
        if (aufgabe != null) h += hZeile + 4 + 12;
        if (zusatz != null) h += 16;
        if (live != null) h += 18;
        h += 34;
        // Karte oben oder unten: weicht dem eigenen Auto und der Markierung aus
        RectangleF oben = new RectangleF(px, HUD + 30, KB, h), unten = new RectangleF(px, H - h - 10, KB, h);
        int kOben = FsKonflikt(oben, ziel), kUnten = FsKonflikt(unten, ziel);
        if (fsKarteOben && kOben > kUnten) fsKarteOben = false;
        else if (!fsKarteOben && kUnten > kOben) fsKarteOben = true;
        float py = fsKarteOben ? oben.Y : unten.Y;
        fsKarteUnten = py + h;
        fsKarteOberkante = py;

        using (SolidBrush b = new SolidBrush(Color.FromArgb(236, 20, 20, 24))) g.FillRectangle(b, px, py, KB, h);
        using (Pen p = new Pen(gelb, 2f)) g.DrawRectangle(p, px, py, KB, h);
        using (SolidBrush b = new SolidBrush(gelb)) g.FillRectangle(b, px, py, 6, h);
        float x = px + 20, y = py + 12;
        g.DrawString(stand, fKlein, grauB, x, y); y += 16;
        g.DrawString(FsTitel[FsNr], fsTitelF, gelbB, x - 1, y); y += 26;
        g.DrawString(text, fsTextF, Brushes.White, new RectangleF(x, y, innen, hText + 4)); y += hText + 8;
        if (aufgabe != null)
        {
            using (SolidBrush b = new SolidBrush(fertig ? gruen : gelb)) g.DrawString(zeile, fHud, b, new RectangleF(x, y, innen, hZeile + 2));
            y += hZeile + 4;
            float f = Math.Max(0f, Math.Min(1f, FsFortschritt()));
            using (SolidBrush b = new SolidBrush(Color.FromArgb(60, 60, 68))) g.FillRectangle(b, x, y, innen, 6);
            using (SolidBrush b = new SolidBrush(fertig ? gruen : gelb)) g.FillRectangle(b, x, y, innen * f, 6);
            y += 12;
        }
        if (zusatz != null) { g.DrawString(zusatz, fKlein, hellB, x, y); y += 16; }
        if (live != null)
            using (SolidBrush b = new SolidBrush(Color.FromArgb(255, 120, 110))) { g.DrawString(live, fKlein, b, x, y); y += 18; }

        // Knoepfe: Zurueck, Beenden, Weiter
        float ky = py + h - 32;
        fsKnopf[0] = FsZeichneKnopf(g, "\u2190 ZUR\u00dcCK", x, ky, 96, false, FsNr > 0);
        fsKnopf[1] = FsZeichneKnopf(g, "BEENDEN (Esc)", x + 104, ky, 112, false, true);
        string weiter = FsNr == FsTitel.Length - 1 ? "RENNEN STARTEN (Enter)" : (aufgabe != null && fsGeschafft < 0 ? "\u00dcBERSPRINGEN (Enter)" : "WEITER (Enter)");
        float wb = FsNr == FsTitel.Length - 1 ? 170 : 150;
        fsKnopf[2] = FsZeichneKnopf(g, weiter, px + KB - 18 - wb, ky, wb, aufgabe == null || fsGeschafft >= 0, true);
    }

    int FsKonflikt(RectangleF r, int ziel)
    {
        r.Inflate(30, 30);
        int k = r.Contains(Spieler.X, Spieler.Y) ? 2 : 0;
        if (ziel >= 0 && r.Contains(Pts[ziel])) k++;
        return k;
    }

    RectangleF FsZeichneKnopf(Graphics g, string text, float x, float y, float w, bool gelbAn, bool sichtbar)
    {
        RectangleF r = new RectangleF(x, y, w, 22);
        if (!sichtbar) return RectangleF.Empty;
        using (SolidBrush b = new SolidBrush(gelbAn ? Color.FromArgb(255, 200, 0) : Color.FromArgb(58, 58, 66))) g.FillRectangle(b, r);
        SizeF sz = g.MeasureString(text, fsKnopfF);
        g.DrawString(text, fsKnopfF, gelbAn ? Brushes.Black : Brushes.White, x + (w - sz.Width) / 2, y + (22 - sz.Height) / 2);
        return r;
    }

    // ================= Zeichnen =================
    public void Zeichne(Graphics g)
    {
        g.CompositingQuality = CompositingQuality.HighSpeed;
        g.InterpolationMode = InterpolationMode.NearestNeighbor;
        Bitmap bild = hintergrund;
        if (hintergrund2 != null && ((long)(Netz.Uhr() / 0.7)) % 2 == 1) bild = hintergrund2;
        g.DrawImageUnscaled(bild, 0, 0);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        if (Winter) ZeichneSpray(g);
        foreach (RennAuto a in Fern) ZeichneAuto(g, a);
        foreach (RennAuto a in Autos) if (!a.Spieler) ZeichneAuto(g, a);
        ZeichneAuto(g, Spieler);
        if (Winter) ZeichneSchneefall(g);
        ZeichneHud(g);
        ZeichneHinweise(g);
    }

    void ZeichneAuto(Graphics g, RennAuto a)
    {
        if (Winter) ZeichneSchlitten(g, a); else ZeichneRennwagen(g, a);
        if (a.Spieler)
        {
            PointF[] pfeil = { new PointF(a.X - 5, a.Y - 20), new PointF(a.X + 5, a.Y - 20), new PointF(a.X, a.Y - 13) };
            g.FillPolygon(Brushes.White, pfeil);
            if (Winter) using (Pen p = new Pen(Color.FromArgb(120, 30, 40, 70), 1f)) g.DrawPolygon(p, pfeil);
        }
        else if (a.Fern)
        {
            // Namensschild ueber den Autos der anderen Spieler
            string n = Kurz(a.Name, 12);
            SizeF sz = g.MeasureString(n, fName);
            using (SolidBrush b = new SolidBrush(Color.FromArgb(170, 0, 0, 0))) g.FillRectangle(b, a.X - sz.Width / 2 - 2, a.Y - 25, sz.Width + 4, sz.Height);
            using (SolidBrush b = new SolidBrush(a.Farbe)) g.DrawString(n, fName, b, a.X - sz.Width / 2, a.Y - 25);
        }
    }

    void ZeichneRennwagen(Graphics g, RennAuto a)
    {
        GraphicsState st = g.Save();
        g.TranslateTransform(a.X, a.Y);
        g.RotateTransform(a.Winkel * 57.29578f);
        using (SolidBrush s = new SolidBrush(Color.FromArgb(80, 0, 0, 0))) g.FillRectangle(s, -10, -5, 24, 13);
        // Reifen
        g.FillRectangle(Brushes.Black, -10, -8, 6, 3);
        g.FillRectangle(Brushes.Black, -10, 5, 6, 3);
        g.FillRectangle(Brushes.Black, 4, -8, 5, 3);
        g.FillRectangle(Brushes.Black, 4, 5, 5, 3);
        using (SolidBrush k = new SolidBrush(a.Farbe))
        using (SolidBrush d = new SolidBrush(ControlPaint.Dark(a.Farbe, 0.1f)))
        {
            g.FillRectangle(d, -13, -7, 3, 14);                       // Heckfluegel
            g.FillRectangle(k, -9, -5, 11, 10);                       // Seitenkaesten
            g.FillPolygon(k, new PointF[] {                           // Rumpf + Nase
                new PointF(-11, -3), new PointF(8, -2.5f), new PointF(13, -1.2f),
                new PointF(13, 1.2f), new PointF(8, 2.5f), new PointF(-11, 3) });
            g.FillRectangle(d, 11, -7, 3, 14);                        // Frontfluegel
        }
        g.FillEllipse(Brushes.White, -4, -2.2f, 4.4f, 4.4f);          // Helm
        g.Restore(st);
    }

    void ZeichneHud(Graphics g)
    {
        using (SolidBrush b = new SolidBrush(Color.FromArgb(22, 22, 26))) g.FillRectangle(b, 0, 0, B, HUD);
        string titel = (Modus == 1 ? "MEHRSPIELER" : Fahrschule ? "FAHRSCHULE" : "RENNEN") + " \u00b7 " + StreckenName.ToUpper();
        g.DrawString(titel, fHud, gelbB, 10, 7);
        float x = 18 + g.MeasureString(titel, fHud).Width;
        List<RennAuto> rang = Rangliste();
        int runde = Math.Max(1, Spieler.Runden + 1);
        if (!Fahrschule) runde = Math.Min(RundenZiel, runde);
        double rz = Zustand == 0 ? 0 : (Spieler.ImZiel ? Spieler.ZielZeit : Zeit - RennStart);
        string[] teile = {
            "Runde " + runde + (Fahrschule ? "" : "/" + RundenZiel),
            "Platz " + (rang.IndexOf(Spieler) + 1) + "/" + rang.Count,
            "Zeit " + FormatZeit(rz),
            "Beste " + FormatZeit(Spieler.BesteRunde),
            (int)(Math.Abs(Spieler.Tempo) * 1.2f) + " km/h" };
        int[] breite = { 86, 80, 106, 110, 70 };
        for (int i = 0; i < teile.Length; i++)
        {
            g.DrawString(teile[i], fHud, Brushes.White, x, 7);
            hudFeld[i] = new RectangleF(x - 3, 4, g.MeasureString(teile[i], fHud).Width + 4, HUD - 8);
            x += breite[i];
        }
        string hilfe = Modus == 1 ? "R: Einzelrennen  Esc: Ende" : Fahrschule ? "Enter: weiter  Esc: Fahrschule beenden" : "P: Pause  R: Neu  M: Mitfahren  Esc: Ende";
        SizeF hs = g.MeasureString(hilfe, fKlein);
        g.DrawString(hilfe, fKlein, grauB, B - 34 - hs.Width, 9);
        g.DrawString("X", fHud, Brushes.White, B - 22, 7);
    }

    void Text(Graphics g, string s, Font f, Color c, float y)
    {
        SizeF sz = g.MeasureString(s, f);
        float x = (B - sz.Width) / 2f;
        using (SolidBrush sh = new SolidBrush(Color.FromArgb(170, 0, 0, 0))) g.DrawString(s, f, sh, x + 3, y - sz.Height / 2 + 3);
        using (SolidBrush b = new SolidBrush(c)) g.DrawString(s, f, b, x, y - sz.Height / 2);
    }

    // gelbe Leiste unter der Kopfzeile (Einladungen und Meldungen)
    void Leiste(Graphics g, string s)
    {
        using (SolidBrush b = new SolidBrush(Color.FromArgb(235, 255, 200, 0))) g.FillRectangle(b, 0, HUD, B, 22);
        SizeF sz = g.MeasureString(s, fHud);
        g.DrawString(s, fHud, Brushes.Black, (B - sz.Width) / 2, HUD + 2);
    }

    void ZeichneHinweise(Graphics g)
    {
        Color gelb = Color.FromArgb(255, 200, 0);

        if (Modus == 1 && Zustand == 0) ZeichneWarten(g);
        else if (Zustand == 0)
        {
            int n = 3 - (int)Math.Floor(Zeit - CountdownStart);
            if (n < 1) n = 1;
            Text(g, n.ToString(), fGross, Color.White, H / 2 + 10);
            if (Modus == 0) Text(g, "Neu hier? F1 startet die Fahrschule", fHud, Color.FromArgb(230, 230, 230), H / 2 + 72);
        }
        else if (Zustand == 1 && Zeit - RennStart < 1.0 && !Fahrschule)
            Text(g, "LOS!", fGross, Color.FromArgb(90, 230, 110), H / 2 + 10);

        if (Zustand == 1 && !Spieler.ImZiel && !(Fahrschule && Pause))
        {
            float hy = Fahrschule && fsKarteOben ? fsKarteUnten + 30 : 80;
            if (Spieler.Verloren) Text(g, "Zur\u00fcck auf die Strecke!", fMittel, gelb, hy);
            else if (Spieler.Abkuerzung) Text(g, "Abk\u00fcrzung z\u00e4hlt nicht \u2013 zur\u00fcck!", fMittel, gelb, hy);
            else if (FalscheRichtung()) Text(g, "Falsche Richtung!", fMittel, gelb, hy);
            else if (Spieler.Runden >= 1 && Zeit - Spieler.RundenStart < 2.5)
            {
                Text(g, "Rundenzeit " + FormatZeit(Spieler.LetzteRunde), fMittel, Color.White, hy);
                if (Spieler.Runden == RundenZiel - 1 && !Fahrschule) Text(g, "Letzte Runde!", fMittel, gelb, hy + 32);
            }
        }

        if (Zustand == 2) ZeichneErgebnis(g);

        if (Pause)
        {
            using (SolidBrush b = new SolidBrush(Color.FromArgb(140, 0, 0, 0))) g.FillRectangle(b, 0, HUD, B, H - HUD);
            // in der Fahrschule in den freien Bereich neben der Karte
            float pm = !Fahrschule ? H / 2 + 20 : fsKarteOben ? (fsKarteUnten + H) / 2f : (HUD + fsKarteOberkante) / 2f;
            Text(g, "PAUSE", fGross, Color.White, pm - 30);
            Text(g, "P = weiterfahren", fMittel, gelb, pm + 30);
        }
        if (Fahrschule) ZeichneFahrschule(g);

        // Einladung zu einem Mehrspieler-Rennen oder Meldung
        Einladung e = OffeneEinladung();
        if (DateTime.Now < meldungBis) Leiste(g, meldung);
        else if (Fahrschule && FsNr == 8 && fsGeschafft < 0)
        {
            int sek = 15 - (int)((fsZeit - fsBeginn) % 15);
            Leiste(g, fsDemoName + " l\u00e4dt zum Rennen ein: Waldkurs, 3 Runden \u00b7 Start in " + sek + " s \u00b7 M = mitfahren");
        }
        else if (e != null)
        {
            int sek = (int)Math.Ceiling((e.StartTicks - DateTime.UtcNow.Ticks) / 1e7);
            string str = (e.Strecke >= 0 && e.Strecke < Strecken.Length) ? Strecken[e.Strecke].Name : "?";
            Leiste(g, e.Host + " l\u00e4dt zum Rennen ein: " + str + ", " + e.Runden + " Runden \u00b7 Start in " + sek + " s \u00b7 M = mitfahren");
        }
    }

    void ZeichneWarten(Graphics g)
    {
        double rest = -Zeit;
        if (rest <= 3.0)
        {
            Text(g, ((int)Math.Ceiling(rest)).ToString(), fGross, Color.White, H / 2 + 10);
            return;
        }
        List<string> t = Teilnehmer();
        int pw = 380, ph = 150 + 20 * t.Count, px = (B - pw) / 2, py = (H - ph) / 2 + 10;
        using (SolidBrush b = new SolidBrush(Color.FromArgb(230, 20, 20, 24))) g.FillRectangle(b, px, py, pw, ph);
        using (Pen p = new Pen(Color.FromArgb(255, 200, 0), 2f)) g.DrawRectangle(p, px, py, pw, ph);
        g.DrawString("MEHRSPIELER-RENNEN", fMittel, gelbB, px + 20, py + 12);
        g.DrawString(StreckenName + " \u00b7 " + RundenZiel + " Runden", fHud, Brushes.White, px + 22, py + 50);
        g.DrawString("Start in " + (int)Math.Ceiling(rest) + " s", fHud, gelbB, px + 22, py + 72);
        g.DrawString("Fahrer:", fKlein, grauB, px + 22, py + 100);
        float y = py + 118;
        foreach (string n in t)
        {
            Color c = n == Ich ? SpielerFarbe : Farben[t.IndexOf(n) % Farben.Length];
            using (SolidBrush b = new SolidBrush(c)) g.FillRectangle(b, px + 24, y + 4, 10, 10);
            g.DrawString(Kurz(n, 24) + (n == Ich ? "  (du)" : ""), fHud, Brushes.White, px + 42, y);
            y += 20;
        }
    }

    void ZeichneErgebnis(Graphics g)
    {
        List<RennAuto> rang = Rangliste();
        int pw = 440, ph = 140 + 25 * rang.Count, px = (B - pw) / 2, py = (H - ph) / 2 + 10;
        using (SolidBrush b = new SolidBrush(Color.FromArgb(230, 20, 20, 24))) g.FillRectangle(b, px, py, pw, ph);
        using (Pen p = new Pen(Color.FromArgb(255, 200, 0), 2f)) g.DrawRectangle(p, px, py, pw, ph);
        int platz = rang.IndexOf(Spieler) + 1;
        g.DrawString(platz == 1 ? "SIEG!" : "ZIEL - Platz " + platz, fMittel, gelbB, px + 20, py + 12);
        float y = py + 58;
        for (int i = 0; i < rang.Count; i++)
        {
            RennAuto a = rang[i];
            string zeit = a.ImZiel ? FormatZeit(a.ZielZeit) : "f\u00e4hrt noch";
            using (SolidBrush b = new SolidBrush(a.Farbe)) g.FillRectangle(b, px + 22, y + 5, 10, 10);
            g.DrawString(string.Format("{0}. {1,-12} {2}", i + 1, Kurz(a.Name, 12), zeit), fListe, a.Spieler ? Brushes.White : hellB, px + 40, y);
            y += 25;
        }
        g.DrawString("Deine beste Runde: " + FormatZeit(Spieler.BesteRunde), fHud, grauB, px + 22, py + ph - 56);
        g.DrawString(Modus == 1 ? "Leertaste = Einzelrennen \u00b7 M = n\u00e4chstes Mehrspieler-Rennen" : "Leertaste = neues Rennen", fHud, Brushes.White, px + 22, py + ph - 32);
    }
}

public class RennFenster : Form
{
    [System.Runtime.InteropServices.DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [System.Runtime.InteropServices.DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);

    Renn renn;
    System.Windows.Forms.Timer takt = new System.Windows.Forms.Timer();
    Stopwatch uhr = new Stopwatch();
    double letzte;
    bool ziehen;
    Point zugStart;
    ToolStripMenuItem statusItem;
    List<ToolStripMenuItem> streckenItems = new List<ToolStripMenuItem>();
    Dictionary<ToolStripMenuItem, int> rundenItems = new Dictionary<ToolStripMenuItem, int>();

    public RennFenster(string ordner, string name)
    {
        try { timeBeginPeriod(1); } catch { }
        renn = new Renn(ordner, name);
        Text = "Rennen";
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(Renn.B, Renn.H);
        DoubleBuffered = true;
        KeyPreview = true;
        BackColor = Color.Black;
        ContextMenuStrip = BaueMenue();
        takt.Interval = 15;
        takt.Tick += (s, e) =>
        {
            double t = uhr.Elapsed.TotalSeconds;
            renn.Schritt((float)(t - letzte));
            letzte = t;
            Invalidate();
        };
        uhr.Start();
        takt.Start();
    }

    protected override void OnShown(EventArgs e) { base.OnShown(e); Activate(); }
    protected override void OnPaintBackground(PaintEventArgs e) { }
    protected override void OnPaint(PaintEventArgs e) { renn.Zeichne(e.Graphics); }
    protected override bool IsInputKey(Keys keyData) { return true; }
    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        renn.OffenesProtokoll();
        renn.Netz.Stop();
        try { timeEndPeriod(1); } catch { }
        base.OnFormClosed(e);
    }

    protected override void OnKeyDown(KeyEventArgs e)
    {
        Taste(e.KeyCode, true);
        if (e.KeyCode == Keys.F1) { if (renn.Fahrschule) renn.BeendeFahrschule(); else renn.StarteFahrschule(); e.Handled = true; return; }
        if (renn.Fahrschule)
        {
            switch (e.KeyCode)
            {
                case Keys.Escape: renn.BeendeFahrschule(); break;
                case Keys.Enter: renn.FsWeiter(); break;
                case Keys.Back: renn.FsZurueck(); break;
                case Keys.R: renn.FsAnDenStart(); break;
                case Keys.M: renn.FsTasteM(); break;
                case Keys.P: renn.Pause = !renn.Pause; break;
            }
            e.Handled = true;
            return;
        }
        switch (e.KeyCode)
        {
            case Keys.Escape: Close(); break;
            case Keys.P: if (renn.Modus == 0 && renn.Zustand != 2) renn.Pause = !renn.Pause; break;
            case Keys.R: renn.NeuesRennen(); break;
            case Keys.M: renn.Mitfahren(); break;
            case Keys.Space: if (renn.Zustand == 2) renn.NeuesRennen(); break;
        }
        e.Handled = true;
        base.OnKeyDown(e);
    }

    protected override void OnKeyUp(KeyEventArgs e) { Taste(e.KeyCode, false); base.OnKeyUp(e); }

    void Taste(Keys k, bool an)
    {
        if (k == Keys.Up || k == Keys.W) renn.Gas = an;
        else if (k == Keys.Down || k == Keys.S) renn.Bremse = an;
        else if (k == Keys.Left || k == Keys.A) renn.Links = an;
        else if (k == Keys.Right || k == Keys.D) renn.Rechts = an;
    }

    protected override void OnDeactivate(EventArgs e)
    {
        renn.Gas = renn.Bremse = renn.Links = renn.Rechts = false;
        if (renn.Modus == 0 && renn.Zustand < 2) renn.Pause = true;
        base.OnDeactivate(e);
    }

    protected override void OnMouseDown(MouseEventArgs e)
    {
        if (e.Button == MouseButtons.Left && e.Y >= Renn.HUD && renn.FsKlick(e.X, e.Y)) return;
        if (e.Button == MouseButtons.Left && e.Y < Renn.HUD)
        {
            if (e.X > Renn.B - 30) { Close(); return; }
            ziehen = true;
            zugStart = e.Location;
        }
        base.OnMouseDown(e);
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        if (ziehen) { Left += e.X - zugStart.X; Top += e.Y - zugStart.Y; }
        base.OnMouseMove(e);
    }

    protected override void OnMouseUp(MouseEventArgs e) { ziehen = false; base.OnMouseUp(e); }

    // Haken im Menue an den aktuellen Stand anpassen (Mehrspieler kann Strecke/Runden wechseln)
    void MarkiereMenue()
    {
        for (int i = 0; i < streckenItems.Count; i++) streckenItems[i].Checked = (i == renn.StreckeNr);
        foreach (KeyValuePair<ToolStripMenuItem, int> kv in rundenItems) kv.Key.Checked = (kv.Value == renn.RundenZiel);
    }

    ContextMenuStrip BaueMenue()
    {
        ContextMenuStrip m = new ContextMenuStrip();
        ToolStripMenuItem fs = new ToolStripMenuItem("Fahrschule starten (F1)");
        fs.Click += (s, e) => { if (renn.Fahrschule) renn.BeendeFahrschule(); else renn.StarteFahrschule(); };
        m.Items.Add(fs);
        m.Items.Add(new ToolStripSeparator());
        m.Items.Add("Neues Einzelrennen", null, (s, e) => renn.NeuesRennen());

        ToolStripMenuItem st = new ToolStripMenuItem("Strecke");
        for (int i = 0; i < Renn.Strecken.Length; i++)
        {
            int nr = i;
            ToolStripMenuItem it = new ToolStripMenuItem(Renn.Strecken[i].Name);
            it.Checked = (i == renn.StreckeNr);
            it.Click += (s, e) => { renn.WaehleStrecke(nr); renn.NeuesRennen(); };
            st.DropDownItems.Add(it);
            streckenItems.Add(it);
        }
        m.Items.Add(st);

        ToolStripMenuItem mp = new ToolStripMenuItem("Mehrspieler");
        mp.DropDownItems.Add("Rennen ausschreiben (Start in 15 s)", null, (s, e) => renn.Ausschreiben());
        mp.DropDownItems.Add("Mitfahren (Taste M)", null, (s, e) => renn.Mitfahren());
        mp.DropDownItems.Add("Zur\u00fcck zum Einzelrennen", null, (s, e) => renn.NeuesRennen());
        mp.DropDownItems.Add(new ToolStripSeparator());
        statusItem = new ToolStripMenuItem("");
        statusItem.Enabled = false;
        mp.DropDownItems.Add(statusItem);
        m.Items.Add(mp);

        ToolStripMenuItem sw = new ToolStripMenuItem("Schwierigkeit");
        Wahl(sw, "Leicht", false, () => renn.KiFaktor = 0.82f);
        Wahl(sw, "Normal", true,  () => renn.KiFaktor = 0.90f);
        Wahl(sw, "Schwer", false, () => renn.KiFaktor = 1.00f);
        m.Items.Add(sw);
        ToolStripMenuItem rd = new ToolStripMenuItem("Runden");
        rundenItems.Add(Wahl(rd, "3 Runden",  true,  () => renn.RundenZiel = 3), 3);
        rundenItems.Add(Wahl(rd, "5 Runden",  false, () => renn.RundenZiel = 5), 5);
        rundenItems.Add(Wahl(rd, "10 Runden", false, () => renn.RundenZiel = 10), 10);
        m.Items.Add(rd);
        m.Items.Add(new ToolStripSeparator());
        m.Items.Add("Beenden", null, (s, e) => Close());
        m.Opening += (s, e) =>
        {
            if (renn.Modus == 0 && renn.Zustand == 1) renn.Pause = true;
            fs.Text = renn.Fahrschule ? "Fahrschule beenden (F1)" : "Fahrschule starten (F1)";
            renn.FsMenueOffen();
            statusItem.Text = renn.Netz.Ok ? "Ordner verbunden \u00b7 du bist " + renn.Ich : "Ordner nicht erreichbar";
            MarkiereMenue();
        };
        return m;
    }

    ToolStripMenuItem Wahl(ToolStripMenuItem eltern, string text, bool an, Action setze)
    {
        ToolStripMenuItem it = new ToolStripMenuItem(text);
        it.Checked = an;
        it.Click += (s, e) =>
        {
            foreach (ToolStripItem x in eltern.DropDownItems)
            {
                ToolStripMenuItem mi = x as ToolStripMenuItem;
                if (mi != null) mi.Checked = false;
            }
            it.Checked = true;
            setze();
            renn.NeuesRennen();
        };
        eltern.DropDownItems.Add(it);
        return it;
    }
}
'@

try {
    Add-Type -TypeDefinition $code -ReferencedAssemblies System.Windows.Forms, System.Drawing -IgnoreWarnings -ErrorAction Stop
    [System.Windows.Forms.Application]::EnableVisualStyles()
    [System.Windows.Forms.Application]::Run((New-Object RennFenster -ArgumentList $status, $meinName))
} catch {
    [System.Windows.Forms.MessageBox]::Show("Das Spiel konnte nicht gestartet werden:`n`n" + $_.Exception.Message, 'Mini-Rennen') | Out-Null
}

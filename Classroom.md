# mBot2 im Unterricht

Speichere dein bisheriges Programm vor dem Hochladen. Die Übertragung kann es ersetzen. Stelle den Roboter so auf, dass er beim Start niemanden gefährdet. Halte den Batterieschalter erreichbar.

## Auf dem iPad arbeiten

1. Öffne **Toolbox**. Du brauchst eine Netzwerkverbindung zur freigegebenen Toolbox. Wähle im Simulator Blockly oder MicroPython und teste das Programm in der Simulation.
2. Öffne bei Blockly den erzeugten Code im MicroPython-Editor. Prüfe den Text, bevor du ihn überträgst.
3. Schalte den Batterieschalter am mBot2 ein. Erlaube Bluetooth auf dem iPad. Öffne **Roboter verbinden** und wähle **Suchen**. Vergleiche Name und Kennung und tippe auf deinen Roboter. Die Konsole zeigt ab der Verbindung neue Ausgaben.
4. Öffne im MicroPython-Editor **Datei → An Roboter senden**. Kontrolliere im iPad-Dialog den Roboter, die Herkunft, den Namen, die Größe und bei Bedarf den Quelltext. Wähle **Ablehnen** oder **Programm ersetzen**. Ohne Antwort endet die Anfrage nach einer Minute.
5. Beobachte den Fortschritt im Roboterfenster. Nach dem Neustart kann der Roboter bereits laufen, bevor die Konsole verbunden ist. Nach einem Neustart verbindet sich die App erneut mit dem Roboter. **Programm übertragen** bestätigt den Empfang der Datei. Prüfe direkt am Roboter, ob dein Programm läuft.

Sichere deine Arbeit vor einem Versionswechsel, einem Wechsel der Betriebsart oder dem Neuladen. Die eingebettete Webseite verwendet einen temporären Speicher.

## Am Computer arbeiten

Du brauchst eine Webanwendung mit Kopplungsfunktion und einen eingerichteten Broker. Computer und iPad müssen diesen Broker erreichen können.

1. Beginne die Kopplung **am Computer** und lasse dort den QR-Code anzeigen.
2. Tippe auf dem iPad auf **Mit Computer verbinden → QR-Code scannen**. Erlaube die Kamera und halte sie vor den Code. Alternativ überträgst du unter **Manuell verbinden** die vollständige Broker-Adresse, Sitzungskennung, den einmaligen Schlüssel und die Gültigkeitsdauer vom Computer.
3. Vergleiche die vollständige Adresse einschließlich `ws://` oder `wss://` und der Portnummer mit der Anzeige am Computer. Der Broker kann Quelltext und Ausgabe lesen. Erlaube bei Bedarf den Zugriff auf das lokale Netzwerk.
   - Bei **Unverschlüsselt** (`ws://`) brauchst du kein Zertifikat. Andere können Schlüssel, Programme, Ausgaben und Roboterbefehle mitlesen oder verändern. Tippe nur in einem vertrauenswürdigen Netz auf **Netz vertrauen und verbinden**. Die Warnung bleibt während der Sitzung sichtbar.
   - In gemeinsam genutzten oder unbekannten Netzen verwende **Verschlüsselt mit TLS** (`wss://`). Bei einem Zertifikatsfehler bitte die Lehrkraft um Hilfe. Ändere die Adresse nicht eigenständig.
4. Lass die App im Vordergrund. Wähle bei Bedarf **Bildschirm während der Sitzung eingeschaltet lassen**. Wähle am Computer schon während der Suche **Verbinden** beim richtigen Roboter. Prüfe vor dem Hochladen die Kennung und das Programm. **Programm übertragen** ersetzt das bisherige Programm ohne weitere Rückfrage am iPad. Der Roboter kann sofort starten.
5. Wähle zum Schluss **Broker-Sitzung beenden**. Beim Wechsel der Betriebsart oder im Hintergrund trennt die App die Verbindung. Die normale Bildschirmsperre wird wieder aktiviert.

## Abbrechen und Trennen

- **Upload abbrechen** verhindert weitere Übertragungsschritte, solange der letzte Dateiblock noch nicht unterwegs ist. Bei einer laufenden Übertragung wird die Bluetooth-Verbindung geschlossen. Eine Teildatei kann zurückbleiben.
- **Bluetooth trennen** beendet den Monitor und gibt den Roboter frei. Die Sitzung mit dem Computer kann bestehen bleiben.
- **Broker-Sitzung beenden** beendet den Zugriff des Computers und trennt Bluetooth. Bei einem Ausfall kann die Freigabe am Broker bis zum Ablauf der Sitzung dauern.
- **Der Roboter kann selbstständig weiterfahren.** Keine dieser Funktionen stoppt ein bereits laufendes Programm. Schalte bei Bedarf den Roboter am Batterieschalter aus. Die App hat keinen geprüften Fernstopp.

## Wenn etwas nicht klappt

| Beobachtung | Nächster Schritt |
| --- | --- |
| Toolbox lädt nicht oder der Simulator fehlt | WLAN prüfen. Für eine Vorschau tippe in der Fußzeile innerhalb von drei Sekunden fünfmal auf **PMG Digital Toolbox** und wähle unter **Version** die passende Vorschau. Die Diagnose funktioniert auch offline. |
| „An Roboter senden“ fehlt | MicroPython öffnen, dann „Datei“. Die Toolbox muss den geprüften Export von main.py anbieten. |
| Kein Roboter sichtbar | Batterie einschalten. Bluetooth und die Berechtigung unter Einstellungen → Datenschutz & Sicherheit prüfen. Andere Bluetooth-Programme wie mBlock schließen. In „Diagnose“ die Simulation ausschalten. |
| Kamera gesperrt | Kamerazugriff in den Einstellungen erlauben oder die vier Angaben manuell eingeben. |
| Adresse nicht auflösbar oder Computer nicht erreichbar | WLAN und Rechnernamen prüfen. Der Computer muss seine erreichbare Netzwerkadresse anzeigen. Bei `ws://` kann die Lehrkraft die private IP-Adresse des Computers verwenden. |
| Netzwerkzugriff blockiert | In Einstellungen → Datenschutz & Sicherheit → Lokales Netzwerk die App zulassen. Dann neu scannen. |
| Verbindung abgelehnt, Zeitlimit oder WebSocket-Fehler | Broker am Computer starten lassen. Port (oft 8766), Firewall und Verbindungsart mit der Lehrkraft prüfen. |
| Kopplung ungültig oder abgelaufen | Am Computer einen neuen Code erzeugen und **Neuen QR-Code scannen** wählen. Schlüssel und QR-Code nicht weitergeben. |
| Verbindung unterbrochen | Im Vordergrund bleiben und die Wiederverbindung abwarten. Bei abgelaufener Sitzung neu koppeln. Status und Roboter prüfen. Die App wiederholt keinen Upload automatisch. |
| Konsole leer | Kurze Ausgaben können beim Neustart verloren gehen. Unter „Diagnose“ mit „Nur Monitor“ ein laufendes Programm beobachten. |
| Upload zu groß | Der Quelltext darf höchstens 65.536 UTF-8-Bytes umfassen. Das Nachrichtenlimit der Verbindung kann kleiner sein. |

Für einen Test ohne Hardware in **Diagnose** die Option **Simulation ohne Roboter** einschalten. Sie gilt auch nach dem Wechsel zur Toolbox oder zum Computer. Die simulierten Roboter führen keinen fremden Python-Code aus.

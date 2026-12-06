# FBL Cancello - app

App per il cancello di casa (box lidar FBL con XIAO ESP32-C6, firmware FBL_LidarTest >= 1.1.0).

- **Bluetooth**: vicino al cancello, anche senza WiFi. Scrive `PIN:COMANDO` sul servizio `6e7a0001-...`.
- **Home Assistant**: da casa o da fuori. Preme i pulsanti `button.fbl_cancello_*` creati dal box via MQTT discovery.
- Conferma tenendo premuto; impronta per i comandi via rete.

Ogni push su `main` compila l'APK con GitHub Actions e lo pubblica nella Release più recente:
`https://github.com/Effebielle/fbl-cancello-app/releases/latest/download/fbl-cancello.apk`

Il secret `KEYSTORE_B64` contiene la chiave di firma (sempre la stessa, così gli aggiornamenti si installano sopra).
iOS: stesso codice; per compilarlo serve un Mac con Xcode.

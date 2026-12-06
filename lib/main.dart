// FBL Cancello - app per il cancello di casa (EffeBiElle / Fabio Balletti, Inzago)
// Due strade per comandare il box lidar (XIAO ESP32-C6, firmware FBL_LidarTest >= 1.1.0):
//  - Bluetooth: vicino al cancello, anche senza WiFi/internet. Scrive "PIN:COMANDO" sulla caratteristica comando.
//  - Home Assistant: da casa o da fuori (VPN / Nabu Casa). Preme i pulsanti button.fbl_cancello_* creati dal box.
// Sicurezza: conferma tenendo premuto il pulsante; impronta/PIN del telefono per i comandi via rete (impostabile).
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

const versioneApp = '1.0.0';
final uuidSrv = Guid('6e7a0001-f8b1-4c3a-9b1e-0fb1ca2c0001');
final uuidCmd = Guid('6e7a0002-f8b1-4c3a-9b1e-0fb1ca2c0001');
final uuidSta = Guid('6e7a0003-f8b1-4c3a-9b1e-0fb1ca2c0001');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AppCancello());
}

class AppCancello extends StatelessWidget {
  const AppCancello({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'FBL Cancello',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: const Color(0xFF1565C0), useMaterial3: true),
        darkTheme: ThemeData(colorSchemeSeed: const Color(0xFF1565C0), brightness: Brightness.dark, useMaterial3: true),
        home: const PaginaCancello(),
      );
}

// ---------------- impostazioni ----------------
class Impostazioni {
  String haUrl = '';
  String haToken = '';
  String pin = '';
  String btNome = 'FBL-Cancello';
  String entStato = 'sensor.fbl_lidar_test_stato_cancello';
  String entApertura = 'sensor.fbl_lidar_test_apertura';
  String entCountdown = 'sensor.fbl_lidar_test_countdown_s';
  String entBlocco = 'binary_sensor.fbl_lidar_test_blocco';
  String prefissoPulsanti = 'button.fbl_cancello_';
  bool improntaRete = true;
  bool improntaBt = false;

  static const _sec = FlutterSecureStorage(aOptions: AndroidOptions(encryptedSharedPreferences: true));

  Future<void> carica() async {
    final p = await SharedPreferences.getInstance();
    haUrl = p.getString('haUrl') ?? haUrl;
    btNome = p.getString('btNome') ?? btNome;
    entStato = p.getString('entStato') ?? entStato;
    entApertura = p.getString('entApertura') ?? entApertura;
    entCountdown = p.getString('entCountdown') ?? entCountdown;
    entBlocco = p.getString('entBlocco') ?? entBlocco;
    prefissoPulsanti = p.getString('prefissoPulsanti') ?? prefissoPulsanti;
    improntaRete = p.getBool('improntaRete') ?? improntaRete;
    improntaBt = p.getBool('improntaBt') ?? improntaBt;
    haToken = await _sec.read(key: 'haToken') ?? '';
    pin = await _sec.read(key: 'pin') ?? '';
  }

  Future<void> salva() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('haUrl', haUrl);
    await p.setString('btNome', btNome);
    await p.setString('entStato', entStato);
    await p.setString('entApertura', entApertura);
    await p.setString('entCountdown', entCountdown);
    await p.setString('entBlocco', entBlocco);
    await p.setString('prefissoPulsanti', prefissoPulsanti);
    await p.setBool('improntaRete', improntaRete);
    await p.setBool('improntaBt', improntaBt);
    await _sec.write(key: 'haToken', value: haToken);
    await _sec.write(key: 'pin', value: pin);
  }
}

// ---------------- logica: Bluetooth + Home Assistant ----------------
enum Via { nessuna, bluetooth, rete }

class Cancello extends ChangeNotifier {
  final imp = Impostazioni();
  Via via = Via.nessuna;
  String stato = '--';
  int? apertura;
  bool bloccato = false;
  int countdown = -1;
  String esito = '';
  String info = 'avvio...';
  bool occupato = false;

  BluetoothDevice? _dev;
  BluetoothCharacteristic? _chCmd;
  StreamSubscription? _subSta, _subConn;
  Timer? _timerRete;

  Future<void> avvia() async {
    await imp.carica();
    await collegaAuto();
  }

  Future<void> collegaAuto() async {
    if (await _btDisponibile() && await collegaBt()) return;
    if (imp.haUrl.isNotEmpty && imp.haToken.isNotEmpty) {
      await collegaRete();
    } else {
      info = 'Cancello non trovato in Bluetooth e Home Assistant non configurato: apri le impostazioni (⚙).';
      notifyListeners();
    }
  }

  Future<bool> _btDisponibile() async {
    try {
      if (!await FlutterBluePlus.isSupported) return false;
      final s = await FlutterBluePlus.adapterState.firstWhere((s) => s != BluetoothAdapterState.unknown).timeout(const Duration(seconds: 3));
      return s == BluetoothAdapterState.on;
    } catch (_) {
      return false;
    }
  }

  // ---- Bluetooth
  Future<bool> collegaBt() async {
    await scollega();
    info = 'Cerco il cancello in Bluetooth...';
    notifyListeners();
    try {
      ScanResult? trovato;
      final sub = FlutterBluePlus.scanResults.listen((l) {
        for (final r in l) {
          if (r.advertisementData.serviceUuids.contains(uuidSrv) || r.device.platformName == imp.btNome || r.advertisementData.advName == imp.btNome) {
            trovato ??= r;
          }
        }
      });
      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 6));
      final t0 = DateTime.now();
      while (trovato == null && DateTime.now().difference(t0).inSeconds < 7) {
        await Future.delayed(const Duration(milliseconds: 200));
      }
      await FlutterBluePlus.stopScan();
      await sub.cancel();
      if (trovato == null) {
        info = 'Cancello non trovato in Bluetooth (sei lontano o il Bluetooth del box è spento).';
        notifyListeners();
        return false;
      }
      final d = trovato!.device;
      await d.connect(timeout: const Duration(seconds: 10), autoConnect: false);
      final servizi = await d.discoverServices();
      final s = servizi.firstWhere((x) => x.uuid == uuidSrv);
      _chCmd = s.characteristics.firstWhere((c) => c.uuid == uuidCmd);
      final chSta = s.characteristics.firstWhere((c) => c.uuid == uuidSta);
      _subSta = chSta.onValueReceived.listen((v) => _datoBt(utf8.decode(v, allowMalformed: true)));
      await chSta.setNotifyValue(true);
      _datoBt(utf8.decode(await chSta.read(), allowMalformed: true));
      _dev = d;
      _subConn = d.connectionState.listen((st) {
        if (st == BluetoothConnectionState.disconnected && via == Via.bluetooth) {
          via = Via.nessuna;
          info = 'Bluetooth scollegato. Premi "Bluetooth" o "Rete" per ricollegarti.';
          notifyListeners();
        }
      });
      via = Via.bluetooth;
      info = 'Collegato in Bluetooth a ${imp.btNome}';
      notifyListeners();
      return true;
    } catch (e) {
      info = 'Errore Bluetooth: $e';
      notifyListeners();
      return false;
    }
  }

  void _datoBt(String t) {
    if (t.startsWith('esito:')) {
      esito = t.substring(6);
    } else {
      final p = t.split('|');
      if (p.length >= 4) {
        stato = p[0];
        apertura = int.tryParse(p[1]);
        bloccato = p[2] == 'bloccato';
        countdown = int.tryParse(p[3]) ?? -1;
      }
    }
    notifyListeners();
  }

  // ---- Home Assistant
  Map<String, String> get _hdr => {'Authorization': 'Bearer ${imp.haToken}', 'Content-Type': 'application/json'};
  String get _base => imp.haUrl.endsWith('/') ? imp.haUrl.substring(0, imp.haUrl.length - 1) : imp.haUrl;

  Future<void> collegaRete() async {
    await scollega();
    info = 'Mi collego a Home Assistant...';
    notifyListeners();
    if (await _leggiRete()) {
      via = Via.rete;
      info = 'Collegato a Home Assistant';
      _timerRete = Timer.periodic(const Duration(seconds: 2), (_) => _leggiRete());
    }
    notifyListeners();
  }

  Future<String?> _stato(String ent) async {
    final r = await http.get(Uri.parse('$_base/api/states/$ent'), headers: _hdr).timeout(const Duration(seconds: 6));
    if (r.statusCode == 401) throw 'token non valido';
    if (r.statusCode != 200) return null;
    return (jsonDecode(r.body) as Map)['state']?.toString();
  }

  Future<bool> _leggiRete() async {
    try {
      final s = await _stato(imp.entStato);
      if (s == null) {
        info = 'Home Assistant risponde, ma non trovo ${imp.entStato}';
        notifyListeners();
        return false;
      }
      stato = (s == 'unavailable') ? 'box non raggiungibile' : s;
      apertura = int.tryParse((await _stato(imp.entApertura) ?? '').split('.').first);
      countdown = int.tryParse((await _stato(imp.entCountdown) ?? '').split('.').first) ?? -1;
      bloccato = (await _stato(imp.entBlocco)) == 'off'; // classe "lock": off = bloccato
      notifyListeners();
      return true;
    } catch (e) {
      info = 'Home Assistant non raggiungibile: $e';
      notifyListeners();
      return false;
    }
  }

  // ---- comandi
  Future<void> comando(String c) async {
    if (occupato) return;
    occupato = true;
    esito = '$c: invio...';
    notifyListeners();
    try {
      if (via == Via.bluetooth && _chCmd != null) {
        if (imp.pin.isEmpty) throw 'manca il PIN nelle impostazioni';
        await _chCmd!.write(utf8.encode('${imp.pin}:$c'), withoutResponse: false);
        esito = '$c inviato in Bluetooth';
      } else if (via == Via.rete) {
        final ent = '${imp.prefissoPulsanti}${c.toLowerCase()}';
        final r = await http
            .post(Uri.parse('$_base/api/services/button/press'), headers: _hdr, body: jsonEncode({'entity_id': ent}))
            .timeout(const Duration(seconds: 8));
        esito = r.statusCode == 200 ? '$c inviato a Home Assistant' : 'Errore Home Assistant ${r.statusCode}';
        Future.delayed(const Duration(milliseconds: 700), _leggiRete);
      } else {
        esito = 'Non collegato: premi Bluetooth o Rete';
      }
    } catch (e) {
      esito = '$c non inviato: $e';
    }
    occupato = false;
    notifyListeners();
  }

  Future<void> scollega() async {
    _timerRete?.cancel();
    _timerRete = null;
    await _subSta?.cancel();
    await _subConn?.cancel();
    _subSta = null;
    _subConn = null;
    _chCmd = null;
    try {
      await _dev?.disconnect();
    } catch (_) {}
    _dev = null;
    via = Via.nessuna;
  }
}

// ---------------- interfaccia ----------------
class PaginaCancello extends StatefulWidget {
  const PaginaCancello({super.key});
  @override
  State<PaginaCancello> createState() => _PaginaCancelloState();
}

class _PaginaCancelloState extends State<PaginaCancello> with WidgetsBindingObserver {
  final g = Cancello();
  final auth = LocalAuthentication();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    g.addListener(() => setState(() {}));
    g.avvia();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    // tornando all'app ricollego se serve
    if (s == AppLifecycleState.resumed && g.via == Via.nessuna) g.collegaAuto();
  }

  Color _colore(String s) {
    if (s == 'chiuso') return const Color(0xFF2E7D32);
    if (s == 'aperto') return const Color(0xFFC62828);
    if (s == 'pedonale') return const Color(0xFF00897B);
    if (s.startsWith('in ') || s.startsWith('fermo')) return const Color(0xFFEF6C00);
    return const Color(0xFF9AA3AE);
  }

  Future<void> _premi(String c) async {
    if (c != 'STOP' && c != 'SBLOCCA' && c != 'BLOCCA') {
      final ok = await showDialog<bool>(context: context, builder: (_) => DialogoConferma(comando: c));
      if (ok != true) return;
    }
    final serveImpronta = (g.via == Via.rete && g.imp.improntaRete) || (g.via == Via.bluetooth && g.imp.improntaBt);
    if (serveImpronta && c != 'STOP') {
      try {
        final ok = await auth.authenticate(localizedReason: 'Conferma il comando $c');
        if (!ok) return;
      } catch (e) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Impronta/PIN non disponibile: $e')));
        return;
      }
    }
    await g.comando(c);
  }

  String _mmss(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final st = g.stato + (g.bloccato ? ' · BLOCCATO' : '');
    Widget btn(String c, String etichetta, IconData ic, Color col) => Expanded(
          child: Padding(
            padding: const EdgeInsets.all(5),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: col, foregroundColor: Colors.white, minimumSize: const Size(0, 64), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
              onPressed: g.via == Via.nessuna || g.occupato ? null : () => _premi(c),
              icon: Icon(ic),
              label: Text(etichetta, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            ),
          ),
        );
    return Scaffold(
      appBar: AppBar(
        title: const Text('FBL Cancello'),
        actions: [
          IconButton(
              icon: const Icon(Icons.settings),
              onPressed: () async {
                await Navigator.push(context, MaterialPageRoute(builder: (_) => PaginaImpostazioni(imp: g.imp)));
                g.collegaAuto();
              }),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => g.collegaAuto(),
        child: ListView(padding: const EdgeInsets.all(14), children: [
          Row(children: [
            Chip(
              avatar: Icon(g.via == Via.bluetooth ? Icons.bluetooth_connected : g.via == Via.rete ? Icons.cloud_done : Icons.link_off, size: 18),
              label: Text(g.via == Via.bluetooth ? 'Bluetooth' : g.via == Via.rete ? 'Home Assistant' : 'non collegato'),
            ),
            const Spacer(),
            TextButton.icon(onPressed: () => g.collegaBt(), icon: const Icon(Icons.bluetooth), label: const Text('Bluetooth')),
            TextButton.icon(onPressed: () => g.collegaRete(), icon: const Icon(Icons.wifi), label: const Text('Rete')),
          ]),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(vertical: 26, horizontal: 12),
            decoration: BoxDecoration(color: _colore(g.stato), borderRadius: BorderRadius.circular(16)),
            child: Text(st, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 32, fontWeight: FontWeight.w800)),
          ),
          const SizedBox(height: 10),
          if (g.apertura != null) ...[
            LinearProgressIndicator(value: (g.apertura!.clamp(0, 100)) / 100, minHeight: 10, borderRadius: BorderRadius.circular(5)),
            const SizedBox(height: 4),
            Text('Aperto al ${g.apertura} %', textAlign: TextAlign.center),
          ],
          if (g.countdown >= 0) Padding(padding: const EdgeInsets.only(top: 6), child: Text('Chiusura automatica tra ${_mmss(g.countdown)}', textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.bold))),
          const SizedBox(height: 14),
          Row(children: [btn('APRI', 'APRI', Icons.directions_car, const Color(0xFF2E7D32)), btn('PEDONALE', 'PEDONALE', Icons.directions_walk, const Color(0xFF00897B))]),
          Row(children: [btn('CHIUDI', 'CHIUDI', Icons.arrow_back, const Color(0xFF1565C0)), btn('STOP', 'STOP', Icons.pan_tool, const Color(0xFFC62828))]),
          Row(children: [btn(g.bloccato ? 'SBLOCCA' : 'BLOCCA', g.bloccato ? 'SBLOCCA' : 'BLOCCA', g.bloccato ? Icons.lock_open : Icons.lock, const Color(0xFF6A1B9A))]),
          const SizedBox(height: 10),
          if (g.esito.isNotEmpty) Text(g.esito, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Text(g.info, textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 18),
          Text('Telecomando e chiave funzionano sempre. Le sicurezze restano alle fotocellule FAAC.\nApp $versioneApp',
              textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodySmall),
        ]),
      ),
    );
  }
}

// conferma: bisogna tenere premuto il pulsante per 1 secondo (niente aperture per sbaglio dalla tasca)
class DialogoConferma extends StatefulWidget {
  final String comando;
  const DialogoConferma({super.key, required this.comando});
  @override
  State<DialogoConferma> createState() => _DialogoConfermaState();
}

class _DialogoConfermaState extends State<DialogoConferma> with SingleTickerProviderStateMixin {
  late final AnimationController a = AnimationController(vsync: this, duration: const Duration(milliseconds: 1000))
    ..addStatusListener((s) {
      if (s == AnimationStatus.completed) Navigator.pop(context, true);
    });
  @override
  void dispose() {
    a.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text('${widget.comando} il cancello?'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Tieni premuto il pulsante finché la barra è piena.'),
          const SizedBox(height: 16),
          GestureDetector(
            onTapDown: (_) => a.forward(),
            onTapUp: (_) => a.reverse(),
            onTapCancel: () => a.reverse(),
            child: AnimatedBuilder(
              animation: a,
              builder: (_, __) => Container(
                height: 64,
                decoration: BoxDecoration(borderRadius: BorderRadius.circular(14), border: Border.all(color: const Color(0xFF1565C0), width: 2)),
                child: Stack(children: [
                  FractionallySizedBox(widthFactor: a.value, child: Container(decoration: BoxDecoration(color: const Color(0xFF1565C0), borderRadius: BorderRadius.circular(12)))),
                  Center(child: Text('TIENI PREMUTO: ${widget.comando}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16))),
                ]),
              ),
            ),
          ),
        ]),
        actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Annulla'))],
      );
}

class PaginaImpostazioni extends StatefulWidget {
  final Impostazioni imp;
  const PaginaImpostazioni({super.key, required this.imp});
  @override
  State<PaginaImpostazioni> createState() => _PaginaImpostazioniState();
}

class _PaginaImpostazioniState extends State<PaginaImpostazioni> {
  late final c = {
    'haUrl': TextEditingController(text: widget.imp.haUrl),
    'haToken': TextEditingController(text: widget.imp.haToken),
    'pin': TextEditingController(text: widget.imp.pin),
    'btNome': TextEditingController(text: widget.imp.btNome),
    'entStato': TextEditingController(text: widget.imp.entStato),
    'entApertura': TextEditingController(text: widget.imp.entApertura),
    'entCountdown': TextEditingController(text: widget.imp.entCountdown),
    'entBlocco': TextEditingController(text: widget.imp.entBlocco),
    'prefissoPulsanti': TextEditingController(text: widget.imp.prefissoPulsanti),
  };
  bool vediToken = false, vediPin = false;

  Widget campo(String k, String etichetta, {bool segreto = false, bool vedi = false, VoidCallback? occhio, TextInputType? tipo, String? aiuto}) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: TextField(
          controller: c[k],
          obscureText: segreto && !vedi,
          keyboardType: tipo,
          decoration: InputDecoration(
            labelText: etichetta,
            helperText: aiuto,
            helperMaxLines: 3,
            border: const OutlineInputBorder(),
            suffixIcon: segreto ? IconButton(icon: Icon(vedi ? Icons.visibility_off : Icons.visibility), onPressed: occhio) : null,
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final i = widget.imp;
    return Scaffold(
      appBar: AppBar(title: const Text('Impostazioni')),
      body: ListView(padding: const EdgeInsets.all(14), children: [
        Text('Bluetooth (vicino al cancello)', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        campo('btNome', 'Nome Bluetooth del box'),
        campo('pin', 'PIN comandi (lo stesso impostato nel box)', segreto: true, vedi: vediPin, occhio: () => setState(() => vediPin = !vediPin), tipo: TextInputType.number),
        SwitchListTile(title: const Text('Chiedi impronta anche in Bluetooth'), value: i.improntaBt, onChanged: (v) => setState(() => i.improntaBt = v)),
        const Divider(),
        Text('Home Assistant (da casa o da fuori)', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        campo('haUrl', 'Indirizzo Home Assistant', aiuto: 'es. http://192.168.1.192:8123 in casa, oppure l\'indirizzo della VPN / Nabu Casa', tipo: TextInputType.url),
        campo('haToken', 'Token di accesso a lunga durata', segreto: true, vedi: vediToken, occhio: () => setState(() => vediToken = !vediToken),
            aiuto: 'In Home Assistant: profilo utente → Sicurezza → Token di accesso a lunga durata → Crea token'),
        SwitchListTile(title: const Text('Chiedi impronta per i comandi via rete'), value: i.improntaRete, onChanged: (v) => setState(() => i.improntaRete = v)),
        ExpansionTile(title: const Text('Nomi delle entità (avanzato)'), children: [
          campo('entStato', 'Sensore stato'),
          campo('entApertura', 'Sensore apertura %'),
          campo('entCountdown', 'Sensore chiusura automatica tra'),
          campo('entBlocco', 'Sensore bloccato'),
          campo('prefissoPulsanti', 'Prefisso pulsanti'),
        ]),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: () async {
            i.haUrl = c['haUrl']!.text.trim();
            i.haToken = c['haToken']!.text.trim();
            i.pin = c['pin']!.text.trim();
            i.btNome = c['btNome']!.text.trim();
            i.entStato = c['entStato']!.text.trim();
            i.entApertura = c['entApertura']!.text.trim();
            i.entCountdown = c['entCountdown']!.text.trim();
            i.entBlocco = c['entBlocco']!.text.trim();
            i.prefissoPulsanti = c['prefissoPulsanti']!.text.trim();
            await i.salva();
            if (context.mounted) Navigator.pop(context);
          },
          child: const Text('Salva'),
        ),
      ]),
    );
  }
}

// FBL Cancello - app per il cancello di casa (EffeBiElle / Fabio Balletti, Inzago)
// Due strade per comandare il box lidar (XIAO ESP32-C6, firmware FBL_LidarTest >= 1.1.0):
//  - Bluetooth: vicino al cancello, anche senza WiFi/internet. Scrive "PIN:COMANDO" sulla caratteristica comando.
//  - Home Assistant: da casa o da fuori (VPN / Nabu Casa). Preme i pulsanti button.fbl_cancello_* creati dal box.
// Sicurezza: conferma tenendo premuto il pulsante; impronta/PIN del telefono per i comandi via rete (impostabile).
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

const versioneApp = '1.1.0';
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
  String haUrlFuori = '';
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
    haUrlFuori = p.getString('haUrlFuori') ?? haUrlFuori;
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
    await p.setString('haUrlFuori', haUrlFuori);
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
    if ((imp.haUrl.isNotEmpty || imp.haUrlFuori.isNotEmpty) && imp.haToken.isNotEmpty) {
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
  String _urlAttivo = '';
  bool daFuori = false;
  String get _base => _urlAttivo.endsWith('/') ? _urlAttivo.substring(0, _urlAttivo.length - 1) : _urlAttivo;

  // prova prima l'indirizzo di casa, poi quello da fuori (Nabu Casa / Cloudflare / VPN)
  Future<void> collegaRete() async {
    await scollega();
    info = 'Mi collego a Home Assistant...';
    notifyListeners();
    final prove = <String>[if (imp.haUrl.isNotEmpty) imp.haUrl, if (imp.haUrlFuori.isNotEmpty) imp.haUrlFuori];
    for (final u in prove) {
      _urlAttivo = u;
      daFuori = u == imp.haUrlFuori && u != imp.haUrl;
      if (await _leggiRete()) {
        via = Via.rete;
        info = daFuori ? 'Collegato a Home Assistant da fuori casa' : 'Collegato a Home Assistant (rete di casa)';
        _timerRete = Timer.periodic(const Duration(seconds: 2), (_) => _leggiRete());
        notifyListeners();
        return;
      }
    }
    notifyListeners();
  }

  Future<String?> _stato(String ent) async {
    final r = await http.get(Uri.parse('$_base/api/states/$ent'), headers: _hdr).timeout(const Duration(seconds: 4));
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
    if (s == AppLifecycleState.resumed && g.via == Via.nessuna) g.collegaAuto();
  }

  Color _colore(String s) {
    if (s == 'chiuso') return const Color(0xFF2E7D32);
    if (s == 'aperto') return const Color(0xFFC62828);
    if (s == 'pedonale') return const Color(0xFF00897B);
    if (s.startsWith('in ') || s.startsWith('fermo')) return const Color(0xFFEF6C00);
    return const Color(0xFF9AA3AE);
  }

  // il comando parte quando il tasto e' stato tenuto premuto abbastanza (STOP subito)
  Future<void> _esegui(String c) async {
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
    final attivo = g.via != Via.nessuna && !g.occupato;
    final st = g.stato + (g.bloccato ? '\nBLOCCATO' : '');
    final (IconData icona, String testoVia) = switch (g.via) {
      Via.bluetooth => (Icons.bluetooth_connected, 'Bluetooth · vicino al cancello'),
      Via.rete => (g.daFuori ? Icons.public : Icons.wifi, g.daFuori ? 'Internet · da fuori casa' : 'WiFi di casa'),
      Via.nessuna => (Icons.link_off, 'Non collegato · tocca per riprovare'),
    };
    Widget tasto(String c, String etichetta, IconData ic, Color col, {bool subito = false}) => Expanded(
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: TastoTenuto(etichetta: etichetta, icona: ic, colore: col, attivo: attivo, subito: subito, onComando: () => _esegui(c)),
          ),
        );
    return Scaffold(
      appBar: AppBar(
        title: const Text('FBL Cancello', style: TextStyle(fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
              icon: const Icon(Icons.settings, size: 28),
              onPressed: () async {
                await Navigator.push(context, MaterialPageRoute(builder: (_) => PaginaImpostazioni(imp: g.imp)));
                g.collegaAuto();
              }),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => g.collegaAuto(),
        child: ListView(padding: const EdgeInsets.fromLTRB(14, 4, 14, 20), children: [
          // una sola riga di collegamento: l'app sceglie da sola (Bluetooth se vicino, altrimenti Home Assistant)
          Material(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => g.collegaAuto(),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(children: [
                  Icon(icona, size: 24),
                  const SizedBox(width: 10),
                  Expanded(child: Text(testoVia, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
                  const Icon(Icons.refresh, size: 22),
                ]),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 12),
            decoration: BoxDecoration(color: _colore(g.stato), borderRadius: BorderRadius.circular(16)),
            child: Text(st, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 30, fontWeight: FontWeight.w800, height: 1.15)),
          ),
          const SizedBox(height: 8),
          if (g.apertura != null && g.apertura! > 3) ...[
            LinearProgressIndicator(value: (g.apertura!.clamp(0, 100)) / 100, minHeight: 8, borderRadius: BorderRadius.circular(4)),
            const SizedBox(height: 4),
            Text('Aperto al ${g.apertura} %', textAlign: TextAlign.center, style: const TextStyle(fontSize: 16)),
          ],
          if (g.countdown >= 0)
            Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('Si chiude da solo tra ${_mmss(g.countdown)}', textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold))),
          const SizedBox(height: 10),
          Text('Tieni premuto il tasto per 2 secondi', textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodyMedium),
          const SizedBox(height: 4),
          Row(children: [tasto('APRI', 'APRI', Icons.directions_car, const Color(0xFF2E7D32)), tasto('PEDONALE', 'PEDONALE', Icons.directions_walk, const Color(0xFF00897B))]),
          Row(children: [tasto('CHIUDI', 'CHIUDI', Icons.arrow_back, const Color(0xFF1565C0)), tasto('STOP', 'STOP', Icons.pan_tool, const Color(0xFFC62828), subito: true)]),
          Row(children: [
            tasto(g.bloccato ? 'SBLOCCA' : 'BLOCCA', g.bloccato ? 'SBLOCCA' : 'BLOCCA', g.bloccato ? Icons.lock_open : Icons.lock, const Color(0xFF6A1B9A)),
          ]),
          const SizedBox(height: 10),
          if (g.esito.isNotEmpty) Text(g.esito, textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
          if (g.via == Via.nessuna) Padding(padding: const EdgeInsets.only(top: 6), child: Text(g.info, textAlign: TextAlign.center, style: const TextStyle(fontSize: 14))),
          const SizedBox(height: 16),
          Text('STOP funziona con un tocco. Telecomando e chiave funzionano sempre; le sicurezze restano alle fotocellule FAAC.  ·  App $versioneApp',
              textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodySmall),
        ]),
      ),
    );
  }
}

// tasto grande: si riempie mentre lo tieni premuto; a riempimento completo vibra e manda il comando
class TastoTenuto extends StatefulWidget {
  final String etichetta;
  final IconData icona;
  final Color colore;
  final bool attivo, subito;
  final VoidCallback onComando;
  const TastoTenuto({super.key, required this.etichetta, required this.icona, required this.colore, required this.attivo, required this.onComando, this.subito = false});
  @override
  State<TastoTenuto> createState() => _TastoTenutoState();
}

class _TastoTenutoState extends State<TastoTenuto> with SingleTickerProviderStateMixin {
  late final AnimationController a = AnimationController(vsync: this, duration: const Duration(milliseconds: 2000), reverseDuration: const Duration(milliseconds: 250))
    ..addStatusListener((s) {
      if (s == AnimationStatus.completed) {
        HapticFeedback.heavyImpact();
        widget.onComando();
        a.value = 0;
      }
    });
  @override
  void dispose() {
    a.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final col = widget.attivo ? widget.colore : widget.colore.withValues(alpha: 0.35);
    return GestureDetector(
      onTapDown: !widget.attivo
          ? null
          : (_) {
              if (widget.subito) {
                HapticFeedback.heavyImpact();
                widget.onComando();
              } else {
                HapticFeedback.selectionClick();
                a.forward();
              }
            },
      onTapUp: (_) => a.reverse(),
      onTapCancel: () => a.reverse(),
      child: AnimatedBuilder(
        animation: a,
        builder: (_, __) => Container(
          height: 92,
          decoration: BoxDecoration(color: col, borderRadius: BorderRadius.circular(16), boxShadow: const [BoxShadow(blurRadius: 3, offset: Offset(0, 2), color: Color(0x33000000))]),
          clipBehavior: Clip.antiAlias,
          child: Stack(children: [
            // riempimento bianco trasparente che sale da sinistra
            FractionallySizedBox(widthFactor: a.value, heightFactor: 1, child: Container(color: Colors.white.withValues(alpha: 0.35))),
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(widget.icona, color: Colors.white, size: 30),
                  const SizedBox(height: 4),
                  FittedBox(fit: BoxFit.scaleDown, child: Text(widget.etichetta, maxLines: 1, style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w800))),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }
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
    'haUrlFuori': TextEditingController(text: widget.imp.haUrlFuori),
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
        campo('haUrl', 'Indirizzo in casa', aiuto: 'es. http://192.168.1.192:8123', tipo: TextInputType.url),
        campo('haUrlFuori', 'Indirizzo da fuori casa (facoltativo)', aiuto: 'es. https://xxxx.ui.nabu.casa oppure https://casa.tuodominio.it', tipo: TextInputType.url),
        campo('haToken', 'Token di accesso a lunga durata', segreto: true, vedi: vediToken, occhio: () => setState(() => vediToken = !vediToken),
            aiuto: 'In Home Assistant: profilo utente → Sicurezza → Token di accesso a lunga durata → Crea token'),
        SwitchListTile(title: const Text('Chiedi impronta per i comandi via rete'), value: i.improntaRete, onChanged: (v) => setState(() => i.improntaRete = v)),
        ExpansionTile(title: const Text('Avanzate (non serve toccarle)'), subtitle: const Text('Nomi dei sensori di Home Assistant, già giusti'), children: [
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
            i.haUrlFuori = c['haUrlFuori']!.text.trim();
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

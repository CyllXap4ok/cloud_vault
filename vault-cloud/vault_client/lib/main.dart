import 'package:material_ui/material_ui.dart';
import 'package:sodium/sodium_sumo.dart';

import 'auth.dart';
import 'auth_view.dart';
import 'config.dart';
import 'server.dart';
import 'server_view.dart';
import 'store.dart';
import 'vault.dart';
import 'vault_view.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final sodium = await SodiumSumoInit.init();
    runApp(VaultApp(crypto: VaultCrypto(sodium)));
  } catch (_) {
    runApp(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: Text('Не удалось запустить библиотеку шифрования.'),
          ),
        ),
      ),
    );
  }
}

class VaultApp extends StatelessWidget {
  const VaultApp({super.key, required this.crypto});
  final VaultCrypto crypto;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: appName,
    theme: ThemeData(
      colorSchemeSeed: const Color(0xFF087F78),
      useMaterial3: true,
    ),
    darkTheme: ThemeData(
      colorSchemeSeed: const Color(0xFF087F78),
      brightness: Brightness.dark,
      useMaterial3: true,
    ),
    home: HomePage(crypto: crypto),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.crypto});
  final VaultCrypto crypto;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _servers = ServerStore();
  late AuthService _auth;
  String _address = defaultServer;

  SignedIn? _session;
  bool _restoring = true;
  String? _restoreError;

  @override
  void initState() {
    super.initState();
    _auth = AuthService(widget.crypto, SessionStore(), server: _address);
    _start();
  }

  /// Адрес сервера мог быть выбран раньше: он главнее вшитого в сборку.
  Future<void> _start() async {
    final address = await resolveServer(_servers);
    if (!mounted) return;
    if (address != _address) {
      setState(() => _address = address);
      _auth = AuthService(widget.crypto, SessionStore(), server: address);
    }
    await _restore();
  }

  Future<void> _restore() async {
    try {
      final session = await _auth.restore();
      if (!mounted) {
        session?.vault.root.dispose();
        return;
      }
      if (session != null) {
        setState(() {
          _session = session;
          _restoreError = null;
        });
      }
    } on VaultError catch (error) {
      // Сервер недоступен: сохранённый вход остаётся, покажем форму.
      if (mounted) setState(() => _restoreError = error.message);
    } catch (_) {
      if (mounted) {
        setState(() => _restoreError = 'Не удалось восстановить вход.');
      }
    } finally {
      if (mounted) setState(() => _restoring = false);
    }
  }

  Future<void> _signOut() async {
    final current = _session;
    if (current == null) return;
    setState(() => _session = null);
    await _auth.signOut(current);
  }

  /// Смена адреса сервера: сохранённый вход и ключ относились к прежнему.
  Future<void> _changeServer() async {
    final previous = _session;
    final address = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (routeContext) => ServerPage(
          address: _address,
          onSaved: (value) => Navigator.of(routeContext).pop(value),
          onCancel: () => Navigator.of(routeContext).pop(),
        ),
      ),
    );
    if (!mounted || address == null || address == _address) return;

    previous?.vault.root.dispose();
    setState(() {
      _session = null;
      _address = address;
      _restoring = true;
      _restoreError = null;
    });
    _auth = AuthService(widget.crypto, SessionStore(), server: address);
    await _restore();
  }

  @override
  Widget build(BuildContext context) {
    if (_restoring) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final session = _session;
    if (session == null) {
      return AuthPage(
        // Новый адрес — новая страница: список способов входа перезапросится.
        key: ValueKey(_address),
        auth: _auth,
        onChangeServer: _changeServer,
        onSignedIn: (signedIn) => setState(() => _session = signedIn),
        initialMessage: _restoreError,
      );
    }
    return VaultPage(
      auth: _auth,
      session: session,
      onSignOut: _signOut,
      onChangeServer: _changeServer,
    );
  }
}

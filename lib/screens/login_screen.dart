import 'dart:async';
import '../widgets/expressive.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../providers/auth_provider.dart';
import '../services/api_service.dart';
import '../services/bookorbit_api_keys.dart';
import '../services/backup_service.dart';
import '../services/log_service.dart';
import '../services/oidc_service.dart';
import '../services/server_backend.dart';
import '../services/settings_sync_service.dart';
import '../services/user_account_service.dart';
import '../services/onedrive/onedrive_client.dart';
import 'bookorbit_set_password_screen.dart';
import '../widgets/backup_restore_dialog.dart';
import '../widgets/bookorbit_forgot_password_dialog.dart';
import '../widgets/overlay_toast.dart';
import '../widgets/setup_link_login.dart';
import '../services/signed_out_playback.dart';
import '../services/audio_player_service.dart';
import '../main.dart' show applyTrustAllCerts, flatNotifier;
import '../l10n/app_localizations.dart';
import '../services/wording.dart';
import '../utils/app_platform.dart';
import '../utils/server_url.dart';

class LoginScreen extends StatefulWidget {
  final SavedAccount? prefillAccount;
  final String? prefillServerUrl;

  const LoginScreen({
    super.key,
    this.prefillAccount,
    this.prefillServerUrl,
  });

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}
class _LoginScreenState extends State<LoginScreen>
    with SingleTickerProviderStateMixin {
  final _formKey = GlobalKey<FormState>();
  final _serverController = TextEditingController();
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _apiKeyController = TextEditingController();
  final _megaEmailController = TextEditingController();
  final _megaPasswordController = TextEditingController();
  final _oneDriveTokenController = TextEditingController();
  final _oneDriveClientIdController = TextEditingController();
  final _usernameFocus = FocusNode();

  bool _obscurePassword = true;
  bool _obscureApiKey = true;
  bool _megaObscurePassword = true;
  bool _showOneDriveTokenInput = false;
  bool _showMoreCloudPlatforms = false;
  bool _isConnecting = false;
  String _protocol = 'https://';
  ServerBackend _backend = ServerBackend.gdrive;
  bool _isCloudMode = true;
  bool _platformChosen = false;

  // Server validation state
  bool _serverValid = false;
  bool _serverChecking = false;
  String? _serverError;
  // Technical reason the last check failed (TLS, timeout, HTTP status, etc.),
  // shown beneath the field so unreachable-in-app-but-fine-in-browser servers
  // are diagnosable instead of just "could not reach server".
  String? _serverErrorDetail;
  Timer? _debounce;

  // Login error
  String? _loginError;

  // OIDC state
  OidcConfig? _oidcConfig;
  bool _isOidcLoading = false;

  // Custom headers (advanced)
  bool _showAdvanced = false;
  bool _trustAllCerts = false;
  final List<(TextEditingController, TextEditingController)> _headerControllers = [];

  // App version
  String _appVersion = '';

  late AnimationController _animController;
  late Animation<double> _fadeAnim;
  late Animation<double> _slideAnim;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    _fadeAnim = CurvedAnimation(
      parent: _animController,
      curve: const Interval(0.0, 0.5, curve: Curves.easeOut),
    );
    _slideAnim = CurvedAnimation(
      parent: _animController,
      curve: const Interval(0.3, 1.0, curve: Curves.easeOutCubic),
    );
    _animController.forward();
    _serverController.addListener(_onServerChanged);
    _loadVersion();
    OneDriveClient.instance.getCustomClientId().then((id) {
      if (id != null && mounted) {
        setState(() => _oneDriveClientIdController.text = id);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final auth = context.read<AuthProvider>();
      final account = widget.prefillAccount;
      if (AppPlatform.isWeb) {
        final serverUrl = serverUrlFromWebOrigin(Uri.base);
        if (serverUrl != null) {
          _setInitialHeaders(account?.customHeaders ?? auth.customHeaders);
          final b = account?.backend ?? auth.backend;
          setState(() {
            _backend = b;
            _isCloudMode = b.isDirectCloud;
            _platformChosen = true;
          });
          _prefillLogin(serverUrl, account?.username ?? auth.username ?? '');
          return;
        }
      }
      if (account != null) {
        _setInitialHeaders(account.customHeaders);
        setState(() {
          _backend = account.backend;
          _isCloudMode = account.backend.isDirectCloud;
          _platformChosen = true;
        });
        _prefillLogin(account.serverUrl, account.username);
        return;
      }
      final requestedServer = widget.prefillServerUrl;
      if (requestedServer != null && requestedServer.isNotEmpty) {
        _setInitialHeaders(auth.customHeaders);
        setState(() {
          _backend = ServerBackend.audiobookshelf;
          _isCloudMode = false;
          _platformChosen = true;
        });
        _prefillLogin(requestedServer, '');
        return;
      }
      // Do not auto-fill fields when adding a new account if any account already exists.
      if (!auth.isAuthenticated &&
          UserAccountService().accounts.isEmpty &&
          auth.serverUrl != null &&
          auth.serverUrl!.isNotEmpty) {
        setState(() {
          _backend = auth.backend;
          _isCloudMode = auth.backend.isDirectCloud;
          _platformChosen = true;
        });
        _prefillLogin(auth.serverUrl!, auth.username ?? '');
      }
    });
  }

  void _prefillLogin(String serverUrl, String username) {
    final resolvedServerUrl = AppPlatform.isWeb
        ? serverUrlFromWebOrigin(Uri.base) ?? serverUrl
        : serverUrl;
    final uri = Uri.tryParse(resolvedServerUrl);
    final protocol = uri?.scheme == 'http' || uri?.scheme == 'https'
        ? '${uri!.scheme}://'
        : _protocol;
    setState(() => _protocol = protocol);
    _serverController.text = resolvedServerUrl.startsWith(protocol)
        ? resolvedServerUrl.substring(protocol.length)
        : resolvedServerUrl;
    _usernameController.text = username;
  }

  void _setInitialHeaders(Map<String, String> headers) {
    for (final (key, value) in _headerControllers) {
      key.dispose();
      value.dispose();
    }
    _headerControllers
      ..clear()
      ..addAll(headers.entries.map(
        (entry) => (
          TextEditingController(text: entry.key),
          TextEditingController(text: entry.value),
        ),
      ));
    if (headers.isNotEmpty) _showAdvanced = true;
  }

  Future<void> _loadVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (mounted) setState(() => _appVersion = 'v${info.version}');
    } catch (_) {}
    if (!AppPlatform.isWeb) {
      try {
        final trust = await PlayerSettings.getTrustAllCerts();
        if (mounted) setState(() => _trustAllCerts = trust);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _animController.dispose();
    _serverController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _apiKeyController.dispose();
    _megaEmailController.dispose();
    _megaPasswordController.dispose();
    _oneDriveTokenController.dispose();
    _oneDriveClientIdController.dispose();
    _usernameFocus.dispose();
    for (final (k, v) in _headerControllers) { k.dispose(); v.dispose(); }
    if (!AppPlatform.lacksPhonePlugins) OidcService().cancel();
    super.dispose();
  }

  String _lastValidatedServer = '';

  String get _resolvedServerUrl {
    if (AppPlatform.isWeb) {
      return serverUrlFromWebOrigin(Uri.base) ?? '';
    }

    final serverText = _serverController.text.trim();
    final cleanUrl = serverText.replaceAll(RegExp(r'^https?://'), '');
    return '$_protocol$cleanUrl';
  }

  /// BookOrbit only says whether it can send email once someone asks, so the
  /// link shows wherever password sign-in is on and the dialog handles a no.
  bool get _canOfferPasswordReset =>
      _backend.isBookOrbit && _serverValid && _oidcConfig?.hasLocalAuth != false;

  void _forgotPassword() {
    final username = _usernameController.text.trim();
    showBookOrbitForgotPassword(
      context,
      serverUrl: _resolvedServerUrl,
      customHeaders: _collectHeaders(),
      initialEmail: username.contains('@') ? username : '',
    );
  }

  /// Re-trigger server validation when custom headers change.
  void _revalidateServer() {
    if (_resolvedServerUrl.isEmpty) return;
    _lastValidatedServer = ''; // Force re-check
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 800), () => _checkServer());
  }

  void _onServerChanged() {
    final text = _serverController.text.trim();
    if (text.isEmpty) {
      setState(() {
        _serverValid = false;
        _serverChecking = false;
        _serverError = null;
        _serverErrorDetail = null;
        _lastValidatedServer = '';
      });
      _debounce?.cancel();
      return;
    }

    // Only invalidate if the server text actually changed from what we validated
    final fullUrl = _resolvedServerUrl;
    if (fullUrl != _lastValidatedServer) {
      setState(() {
        _serverValid = false;
        _serverChecking = true;
        _serverError = null;
      });
    } else {
      // Same server, just re-checking — keep fields visible
      setState(() {
        _serverChecking = true;
        _serverError = null;
      });
    }

    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 800), () => _checkServer());
  }

  Map<String, String> _collectHeaders() {
    final headers = <String, String>{};
    for (final (keyCtrl, valCtrl) in _headerControllers) {
      final k = keyCtrl.text.trim();
      final v = valCtrl.text.trim();
      if (k.isNotEmpty && v.isNotEmpty) headers[k] = v;
    }
    return headers;
  }

  Future<void> _checkServer() async {
    final fullUrl = _resolvedServerUrl;
    if (fullUrl.isEmpty) return;

    try {
      final headers = _collectHeaders();
      final backend = _backend;
      final result = await ApiService.pingServerDetailed(
        fullUrl,
        customHeaders: headers,
        backend: backend,
      );
      final ok = result.ok;
      if (!mounted) return;
      if (_resolvedServerUrl != fullUrl || _backend != backend) return;

      setState(() {
        _serverChecking = false;
        _serverValid = ok;
        _serverError = ok ? null : AppLocalizations.of(context)!.loginCouldNotReachServer;
        _serverErrorDetail = ok ? null : result.detail;
        if (ok) {
          _lastValidatedServer = fullUrl;
        } else {
          _oidcConfig = null;
          _lastValidatedServer = '';
        }
      });

      if (ok && !AppPlatform.lacksPhonePlugins) {
        final check = backend.isBookOrbit
            ? OidcService.checkBookOrbitOidc(fullUrl, customHeaders: headers)
            : OidcService.checkOidcEnabled(fullUrl, customHeaders: headers);
        check.then((config) {
          if (mounted && _resolvedServerUrl == fullUrl && _backend == backend) {
            setState(() => _oidcConfig = config);
          }
        });

        // Don't auto-focus — user may still be typing IP:port
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _serverChecking = false;
        _serverValid = false;
        _serverError = AppLocalizations.of(context)!.loginCouldNotReachServer;
        _serverErrorDetail = e.toString();
        _oidcConfig = null;
      });
    }
  }

  Future<void> _handleLogin() async {
    final apiKey = _apiKeyController.text.trim();

    if (_backend.isBookOrbit && BookOrbitApiService.passwordLink(apiKey) != null) {
      final link = Uri.parse(apiKey);
      _apiKeyController.clear();
      setState(() {});
      final signedIn = await handleSetupLinkLogin(context, link, customHeaders: _collectHeaders());
      if (signedIn && mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
      return;
    }

    // A magic link carries its server, so an empty address can come from it.
    final linkServer = _backend.isBookOrbit && _serverController.text.trim().isEmpty
        ? BookOrbitApiService.serverFromMagicLink(apiKey)
        : null;
    if (linkServer != null) {
      setState(() {
        _protocol = '${linkServer.scheme}://';
        _serverController.text = linkServer.toString().replaceFirst(RegExp(r'^https?://'), '');
        _serverValid = false;
      });
    }

    // Skip form validation when an API key is supplied — the username
    // field's required-validator would otherwise block the submit.
    if (apiKey.isEmpty && !_formKey.currentState!.validate()) return;

    // Validate server first if not yet checked
    if (!_serverValid) {
      await _checkServer();
      if (!_serverValid) {
        setState(() => _loginError = _serverError ?? AppLocalizations.of(context)!.loginCouldNotReachServer);
        return;
      }
    }

    setState(() {
      _isConnecting = true;
      _loginError = null;
    });

    final auth = context.read<AuthProvider>();
    final fullUrl = _resolvedServerUrl;

    final headers = _collectHeaders();

    final success = apiKey.isNotEmpty && _backend.isBookOrbit && !boLooksLikeApiKey(apiKey)
        ? await auth.login(
            serverUrl: fullUrl,
            username: '',
            password: '',
            customHeaders: headers,
            backend: _backend,
            magicLink: apiKey,
            l: AppLocalizations.of(context),
          )
        : apiKey.isNotEmpty
        ? await auth.loginWithApiKey(
            serverUrl: fullUrl,
            apiKey: apiKey,
            customHeaders: headers,
            backend: _backend,
            l: AppLocalizations.of(context),
          )
        : await auth.login(
            serverUrl: fullUrl,
            username: _usernameController.text.trim(),
            password: _passwordController.text,
            customHeaders: headers,
            backend: _backend,
            l: AppLocalizations.of(context),
          );

    if (mounted) {
      setState(() => _isConnecting = false);

      if (!success && auth.needsNewBookOrbitPassword) {
        final signedIn = await Navigator.of(context).push<bool>(MaterialPageRoute(
          builder: (_) => BookOrbitSetPasswordScreen.replaceStarting(
            serverUrl: fullUrl,
            username: _usernameController.text.trim(),
            currentPassword: _passwordController.text,
            customHeaders: headers,
          ),
        ));
        if (!mounted) return;
        if (signedIn == true) {
          _passwordController.clear();
          if (Navigator.of(context).canPop()) Navigator.of(context).pop();
        } else {
          setState(() => _loginError = auth.errorMessage ?? AppLocalizations.of(context)!.loginFailed);
        }
      } else if (!success) {
        setState(() {
          _loginError = auth.errorMessage ?? AppLocalizations.of(context)!.loginFailed;
        });
      } else {
        TextInput.finishAutofillContext();
        FocusManager.instance.primaryFocus?.unfocus();
        if (Navigator.of(context).canPop()) {
          // If pushed as a route (e.g. Add Account), pop back
          Navigator.of(context).pop();
        }
      }
    }
  }

  Future<void> _handleOidcLogin() async {
    if (AppPlatform.lacksPhonePlugins || !_serverValid) return;

    setState(() {
      _isOidcLoading = true;
      _loginError = null;
    });

    final fullUrl = _resolvedServerUrl;

    final headers = _collectHeaders();
    final oidc = OidcService();
    BookOrbitOidcProvider? provider;
    if (_backend.isBookOrbit) {
      final providers = _oidcConfig?.bookOrbitProviders ?? const <BookOrbitOidcProvider>[];
      provider = providers.length == 1 ? providers.single : await _pickOidcProvider(providers);
      if (!mounted) return;
      if (provider == null) {
        setState(() => _isOidcLoading = false);
        return;
      }
    }
    final callbackUri = provider != null
        ? await oidc.startBookOrbitLogin(fullUrl, provider, customHeaders: headers)
        : await oidc.startLogin(fullUrl, customHeaders: headers);
    if (callbackUri == null) {
      if (!mounted) return;
      // Quiet path: user just dismissed the popup. Don't surface an error.
      if (oidc.lastWasUserCancel) {
        setState(() => _isOidcLoading = false);
        return;
      }
      final base = AppLocalizations.of(context)!.loginSsoFailed;
      final detail = oidc.lastError;
      setState(() {
        _isOidcLoading = false;
        _loginError = detail != null ? '$base\n\n$detail' : base;
      });
      return;
    }

    final result = provider != null
        ? await oidc.handleBookOrbitCallback(callbackUri)
        : await oidc.handleCallback(callbackUri);
    if (result != null && mounted) {
      FocusManager.instance.primaryFocus?.unfocus();
      final auth = context.read<AuthProvider>();
      final success = await auth.loginWithOidc(
        serverUrl: fullUrl,
        result: result,
        customHeaders: headers,
        backend: provider != null ? ServerBackend.bookorbit : ServerBackend.audiobookshelf,
        l: AppLocalizations.of(context),
      );
      if (mounted) {
        setState(() => _isOidcLoading = false);
        if (!success) {
          setState(() => _loginError = auth.errorMessage ?? AppLocalizations.of(context)!.loginSsoFailed);
        } else if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      }
    } else if (mounted) {
      final base = AppLocalizations.of(context)!.loginSsoAuthFailed;
      final detail = oidc.lastError;
      setState(() {
        _isOidcLoading = false;
        _loginError = detail != null ? '$base\n\n$detail' : base;
      });
    }
  }

  Future<BookOrbitOidcProvider?> _pickOidcProvider(List<BookOrbitOidcProvider> providers) {
    if (providers.isEmpty) return Future.value(null);
    final l = AppLocalizations.of(context)!;
    return showDialog<BookOrbitOidcProvider>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(l.loginChooseSsoProvider),
        children: [
          for (final p in providers)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, p),
              child: Text(p.displayName),
            ),
        ],
      ),
    );
  }

  String _oidcButtonText(AppLocalizations l) {
    final providers = _oidcConfig!.bookOrbitProviders;
    if (providers.isEmpty) return _oidcConfig!.buttonText;
    return providers.length == 1
        ? l.loginSignInWithProvider(providers.single.displayName)
        : l.loginSignInWithSso;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context)!;

    return Scaffold(
      resizeToAvoidBottomInset: true,
      body: Container(
        decoration: flatNotifier.value ? null : BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            stops: const [0.0, 0.4, 0.7, 1.0],
            colors: [
              cs.primary.withValues(alpha: 0.15),
              cs.primary.withValues(alpha: 0.05),
              cs.surface,
              cs.surface,
            ],
          ),
        ),
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isWide = constraints.maxWidth >= 720;
              final horizontalPadding = isWide ? 40.0 : 28.0;
              final verticalPadding = isWide ? 32.0 : 24.0;
              final availableHeight =
                  constraints.maxHeight - (verticalPadding * 2);
              return SingleChildScrollView(
                padding: EdgeInsets.symmetric(
                  horizontal: horizontalPadding,
                  vertical: verticalPadding,
                ),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: 520,
                      minHeight: availableHeight > 0 ? availableHeight : 0,
                    ),
                    child: SizedBox(
                      width: double.infinity,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                  // ── Logo + Tagline ──
                  FadeTransition(
                    opacity: _fadeAnim,
                    child: Column(
                      children: [
                        // Wave icon with glow
                        Container(
                          width: 100,
                          height: 100,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: cs.primary.withValues(alpha: 0.3),
                                blurRadius: 40,
                                spreadRadius: 8,
                              ),
                            ],
                          ),
                          child: Container(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: cs.primary.withValues(alpha: 0.1),
                              border: Border.all(
                                color: cs.primary.withValues(alpha: 0.15),
                                width: 1.5,
                              ),
                            ),
                            child: Center(
                              child: Image.asset(
                                'assets/icon/brand_logo.png',
                                width: 52,
                                height: 52,
                                fit: BoxFit.contain,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 28),
                        Text(
                          l.appTitle,
                          style: tt.headlineMedium?.copyWith(
                            fontWeight: FontWeight.w200,
                            color: cs.onSurface,
                            letterSpacing: 10,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          Wording.of(context).loginTagline,
                          style: tt.bodyLarge?.copyWith(
                            color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                            fontWeight: FontWeight.w400,
                            letterSpacing: 0.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 40),

                  // ── Glass form card ──
                  SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, 0.12),
                      end: Offset.zero,
                    ).animate(_slideAnim),
                    child: FadeTransition(
                      opacity: _slideAnim,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(24),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                          child: Container(
                            padding: const EdgeInsets.all(24),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
                              borderRadius: BorderRadius.circular(24),
                              border: Border.all(
                                color: cs.outlineVariant.withValues(alpha: 0.15),
                              ),
                            ),
                            child: Form(
                              key: _formKey,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // Section label
                                  Padding(
                                    padding: const EdgeInsets.only(left: 4, bottom: 16),
                                    child: Text(
                                      AppPlatform.isWeb ? l.loginSignIn : l.loginConnectToServer,
                                      style: tt.titleSmall?.copyWith(
                                        color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),

                                  if (context.watch<AuthProvider>().isSignedOut) ...[
                                    _buildSignedOutSyncNote(cs),
                                    const SizedBox(height: 12),
                                  ],
                                  _buildBackendPicker(cs),
                                  if (!_platformChosen) ...[
                                    const SizedBox(height: 16),
                                    _buildPlatformCards(cs, tt),
                                  ] else ...[
                                    const SizedBox(height: 10),
                                    Align(
                                      alignment: Alignment.centerLeft,
                                      child: TextButton.icon(
                                        style: TextButton.styleFrom(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          visualDensity: VisualDensity.compact,
                                        ),
                                        icon: const Icon(Icons.arrow_back_rounded, size: 16),
                                        label: Text('All ${_isCloudMode ? 'Cloud' : 'Self-Hosted'} Platforms'),
                                        onPressed: (_isConnecting || _isOidcLoading)
                                            ? null
                                            : () => setState(() {
                                                  _platformChosen = false;
                                                  _loginError = null;
                                                }),
                                      ),
                                    ),
                                  if (_backend.isBookOrbit) ...[
                                    const SizedBox(height: 10),
                                    _buildBookOrbitNotice(cs),
                                  ],
                                  if (_backend.isGDrive) ...[
                                    const SizedBox(height: 12),
                                    _buildGDriveSection(cs, tt),
                                  ] else if (_backend.isMega) ...[
                                    const SizedBox(height: 12),
                                    _buildMegaSection(cs, tt),
                                  ] else if (_backend.isOneDrive) ...[
                                    const SizedBox(height: 12),
                                    _buildOneDriveSection(cs, tt),
                                  ] else ...[
                                    const SizedBox(height: 14),

                                    if (!AppPlatform.isWeb) _buildInputField(
                                      controller: _serverController,
                                    label: l.loginServerAddress,
                                    hint: l.loginServerHint,
                                    helperText: l.loginServerHelper,
                                    keyboardType: TextInputType.url,
                                    textInputAction: TextInputAction.next,
                                    onFieldSubmitted: (_) {
                                      if (!_serverValid && !_serverChecking) {
                                        _checkServer().then((_) {
                                          if (mounted && _serverValid) _usernameFocus.requestFocus();
                                        });
                                      } else if (_serverValid) {
                                        _usernameFocus.requestFocus();
                                      }
                                    },
                                    cs: cs,
                                    prefixIcon: Padding(
                                      padding: const EdgeInsets.only(left: 8),
                                      child: DropdownButtonHideUnderline(
                                        child: DropdownButton<String>(
                                          value: _protocol,
                                          isDense: true,
                                          style: TextStyle(
                                            color: cs.primary,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                          items: const [
                                            DropdownMenuItem(
                                              value: 'https://',
                                              child: Text('https://'),
                                            ),
                                            DropdownMenuItem(
                                              value: 'http://',
                                              child: Text('http://'),
                                            ),
                                          ],
                                          onChanged: (v) {
                                            if (v != null) {
                                              setState(() {
                                                _protocol = v;
                                                _serverValid = false;
                                              });
                                              _onServerChanged();
                                            }
                                          },
                                        ),
                                      ),
                                    ),
                                    suffixIcon: _serverChecking
                                        ? const Padding(
                                            padding: EdgeInsets.all(14),
                                            child: SizedBox(
                                              width: 18, height: 18,
                                              child: AdaptiveSpinner(strokeWidth: 2),
                                            ),
                                          )
                                        : _serverValid
                                            ? Icon(Icons.check_circle_rounded,
                                                color: Colors.green.shade400, size: 22)
                                            : _serverError != null
                                                ? Icon(Icons.error_outline_rounded,
                                                    color: cs.error, size: 22)
                                                : null,
                                    borderColor: _serverValid
                                        ? Colors.green.shade400.withValues(alpha: 0.4)
                                        : _serverError != null
                                            ? cs.error.withValues(alpha: 0.4)
                                            : null,
                                    errorText: _serverError,
                                  ),

                                  if (_serverErrorDetail != null) ...[
                                    const SizedBox(height: 6),
                                    Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 4),
                                      child: Text(
                                        _serverErrorDetail!,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                                        ),
                                      ),
                                    ),
                                  ],

                                  // Advanced: Custom Headers — must be before server validation
                                  const SizedBox(height: 8),
                                  GestureDetector(
                                    onTap: () => setState(() => _showAdvanced = !_showAdvanced),
                                    child: Row(
                                      children: [
                                        Icon(_showAdvanced ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                                          size: 18, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
                                        const SizedBox(width: 4),
                                        Text(l.loginAdvanced, style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant.withValues(alpha: 0.5))),
                                      ],
                                    ),
                                  ),
                                  if (_showAdvanced) ...[
                                    const SizedBox(height: 8),
                                    Text(l.loginCustomHttpHeaders, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant.withValues(alpha: 0.7))),
                                    const SizedBox(height: 4),
                                    Text(l.loginCustomHeadersDescription,
                                      style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant.withValues(alpha: 0.4))),
                                    const SizedBox(height: 8),
                                    ..._headerControllers.asMap().entries.map((entry) {
                                      final i = entry.key;
                                      final (keyCtrl, valCtrl) = entry.value;
                                      return Padding(
                                        padding: const EdgeInsets.only(bottom: 8),
                                        child: Row(
                                          children: [
                                            Expanded(
                                              flex: 2,
                                              child: TextField(
                                                controller: keyCtrl,
                                                style: TextStyle(fontSize: 13, color: cs.onSurface),
                                                onChanged: (_) => _revalidateServer(),
                                                decoration: InputDecoration(
                                                  hintText: l.loginHeaderName,
                                                  hintStyle: TextStyle(color: cs.onSurfaceVariant.withValues(alpha: 0.3), fontSize: 13),
                                                  filled: true,
                                                  fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                                                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              flex: 3,
                                              child: TextField(
                                                controller: valCtrl,
                                                style: TextStyle(fontSize: 13, color: cs.onSurface),
                                                onChanged: (_) => _revalidateServer(),
                                                decoration: InputDecoration(
                                                  hintText: l.loginHeaderValue,
                                                  hintStyle: TextStyle(color: cs.onSurfaceVariant.withValues(alpha: 0.3), fontSize: 13),
                                                  filled: true,
                                                  fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                                                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 4),
                                            GestureDetector(
                                              onTap: () {
                                                setState(() {
                                                  _headerControllers[i].$1.dispose();
                                                  _headerControllers[i].$2.dispose();
                                                  _headerControllers.removeAt(i);
                                                });
                                                _revalidateServer();
                                              },
                                              child: Icon(Icons.close_rounded, size: 18, color: cs.error.withValues(alpha: 0.6)),
                                            ),
                                          ],
                                        ),
                                      );
                                    }),
                                    GestureDetector(
                                      onTap: () => setState(() {
                                        _headerControllers.add((TextEditingController(), TextEditingController()));
                                      }),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(vertical: 8),
                                        child: Row(
                                          mainAxisAlignment: MainAxisAlignment.center,
                                          children: [
                                            Icon(Icons.add_rounded, size: 16, color: cs.primary),
                                            const SizedBox(width: 4),
                                            Text(l.loginAddHeader, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.primary)),
                                          ],
                                        ),
                                      ),
                                    ),
                                    if (!AppPlatform.isWeb) ...[
                                      const SizedBox(height: 8),
                                      const Divider(height: 1),
                                      const SizedBox(height: 4),
                                      Text(l.loginSelfSignedCertificates, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant.withValues(alpha: 0.7))),
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Text(
                                              l.loginTrustAllCertificates,
                                              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant.withValues(alpha: 0.4)),
                                            ),
                                          ),
                                          Transform.scale(
                                            scale: 0.8,
                                            child: Switch(
                                              value: _trustAllCerts,
                                              onChanged: (v) async {
                                                setState(() => _trustAllCerts = v);
                                                await PlayerSettings.setTrustAllCerts(v);
                                                applyTrustAllCerts(v);
                                                _revalidateServer();
                                              },
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                    const SizedBox(height: 8),
                                    const Divider(height: 1),
                                    const SizedBox(height: 8),
                                    Text(_backend.isBookOrbit ? l.loginBoKeyOrLink : l.loginApiKey, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant.withValues(alpha: 0.7))),
                                    const SizedBox(height: 4),
                                    Text(_backend.isBookOrbit ? l.loginBoKeyOrLinkDescription : l.loginApiKeyDescription,
                                      style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant.withValues(alpha: 0.4))),
                                    const SizedBox(height: 8),
                                    TextField(
                                      controller: _apiKeyController,
                                      obscureText: _obscureApiKey,
                                      autocorrect: false,
                                      enableSuggestions: false,
                                      style: TextStyle(fontSize: 13, color: cs.onSurface),
                                      onChanged: (_) => setState(() {}),
                                      decoration: InputDecoration(
                                        hintText: _backend.isBookOrbit ? l.loginBoKeyOrLink : l.loginApiKey,
                                        hintStyle: TextStyle(color: cs.onSurfaceVariant.withValues(alpha: 0.3), fontSize: 13),
                                        filled: true,
                                        fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                        prefixIcon: Icon(Icons.vpn_key_rounded, size: 18, color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
                                        suffixIcon: IconButton(
                                          icon: Icon(
                                            _obscureApiKey ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                                            size: 18,
                                            color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                                          ),
                                          onPressed: () => setState(() => _obscureApiKey = !_obscureApiKey),
                                        ),
                                      ),
                                    ),
                                  ],

                                  // Credentials — always visible
                                  _buildCredentialFields(cs, tt),
                                ],
                              ],
                              ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                  if (SignedOutPlayback.available && !context.watch<AuthProvider>().isSignedOut) ...[
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: FilledButton.tonalIcon(
                        key: const Key('play-downloads-signed-out'),
                        icon: const Icon(Icons.download_done_rounded),
                        label: Text(l.loginPlayDownloads),
                        style: FilledButton.styleFrom(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                        onPressed: () {
                          final account = SignedOutPlayback.expiredAccount();
                          if (account != null) {
                            context.read<AuthProvider>().continueSignedOut(account);
                          }
                        },
                      ),
                    ),
                  ],

                  // ── Version + Restore pill ──
                  const SizedBox(height: 32),
                  FadeTransition(
                    opacity: _fadeAnim,
                    child: Column(
                      children: [
                        Text(
                          _appVersion,
                          style: tt.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                            letterSpacing: 1,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            ActionChip(
                              avatar: Icon(Icons.restore_rounded, size: 16,
                                color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
                              label: Text(l.loginRestoreFromBackup,
                                style: tt.labelSmall?.copyWith(
                                  color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                                )),
                              backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.3),
                              side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.15)),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(20),
                              ),
                              onPressed: _restoreFromBackup,
                            ),
                            if (!_isCloudMode)
                              ActionChip(
                                key: const Key('paste-login-link'),
                                avatar: Icon(Icons.content_paste_rounded, size: 16,
                                  color: cs.onSurfaceVariant.withValues(alpha: 0.6)),
                                label: Text(l.loginPasteLink,
                                  style: tt.labelSmall?.copyWith(
                                    color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                                  )),
                                backgroundColor: cs.surfaceContainerHighest.withValues(alpha: 0.3),
                                side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.15)),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(20),
                                ),
                                onPressed: _pasteLoginLink,
                              ),
                          ],
                        )
                      ],
                    ),
                  ),

                  // ── Saved accounts quick-switch ──
                  _buildSavedAccounts(cs, tt),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  /// Signing back in after the session ended: say which account the
  /// listening done since then belongs to, since only that one sends it up.
  Widget _buildSignedOutSyncNote(ColorScheme cs) {
    final l = AppLocalizations.of(context)!;
    final tt = Theme.of(context).textTheme;
    final auth = context.read<AuthProvider>();
    final server = (auth.serverUrl ?? '')
        .replaceAll(RegExp(r'^https?://'), '')
        .replaceAll(RegExp(r'/+$'), '');
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: 0.25)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.sync_rounded, size: 18, color: cs.primary),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            l.signedOutSyncNote(auth.username ?? '', server),
            style: tt.bodySmall?.copyWith(color: cs.onSurface, height: 1.4),
          ),
        ),
      ]),
    );
  }

  /// BookOrbit support is new; say so before anyone signs in.
  Widget _buildBookOrbitNotice(ColorScheme cs) {
    final l = AppLocalizations.of(context)!;
    final tt = Theme.of(context).textTheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      decoration: BoxDecoration(
        color: cs.error.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.error.withValues(alpha: 0.3)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(l.loginBookOrbitPreview, style: tt.bodySmall?.copyWith(color: cs.error, height: 1.4)),
        Wrap(children: [
          TextButton.icon(
            onPressed: () => launchUrl(
              Uri.parse('https://github.com/pounat/absorb'),
              mode: LaunchMode.externalApplication,
            ),
            icon: const Icon(Icons.code_rounded, size: 16),
            label: const Text('GitHub'),
            style: TextButton.styleFrom(
              foregroundColor: cs.error,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
          ),
          TextButton.icon(
            onPressed: () => LogService().contactEmail(),
            icon: const Icon(Icons.email_outlined, size: 16),
            label: Text(l.contact),
            style: TextButton.styleFrom(
              foregroundColor: cs.error,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
          ),
          TextButton.icon(
            onPressed: () => launchUrl(
              Uri.parse('https://discord.gg/vkEg8w7RUd'),
              mode: LaunchMode.externalApplication,
            ),
            icon: const Icon(Icons.discord, size: 16),
            label: Text(l.joinDiscord),
            style: TextButton.styleFrom(
              foregroundColor: cs.error,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
          ),
        ]),
      ]),
    );
  }

  Widget _buildBackendPicker(ColorScheme cs) {
    return Semantics(
      label: AppLocalizations.of(context)!.loginServerType,
      child: SizedBox(
        width: double.infinity,
        child: SegmentedButton<bool>(
          key: const Key('login-backend-picker'),
          showSelectedIcon: false,
          style: SegmentedButton.styleFrom(
            visualDensity: VisualDensity.compact,
            textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          segments: const [
            ButtonSegment(
              value: true,
              icon: Icon(Icons.cloud_outlined, size: 17),
              label: Text('Cloud'),
            ),
            ButtonSegment(
              value: false,
              icon: Icon(Icons.dns_outlined, size: 17),
              label: Text('Self-Hosted'),
            ),
          ],
          selected: {_isCloudMode},
          onSelectionChanged: _isConnecting || _isOidcLoading
              ? null
              : (selection) {
                  final cloud = selection.first;
                  if (cloud == _isCloudMode) return;
                  setState(() {
                    _isCloudMode = cloud;
                    _platformChosen = false;
                    _backend = cloud
                        ? ServerBackend.gdrive
                        : ServerBackend.audiobookshelf;
                    _oidcConfig = null;
                    _loginError = null;
                    _apiKeyController.clear();
                  });
                },
        ),
      ),
    );
  }

  Widget _buildPlatformCards(ColorScheme cs, TextTheme tt) {
    final primaryItems = _isCloudMode
        ? const [
            (
              backend: ServerBackend.gdrive,
              title: 'Google Drive',
              subtitle: 'Stream audiobooks & ebooks with Firebase sync',
              icon: Icons.add_to_drive_rounded,
              isBeta: false,
            ),
            (
              backend: ServerBackend.mega,
              title: 'MEGA Cloud',
              subtitle: 'Encrypted streaming with MEGA Drive sync',
              icon: Icons.cloud_outlined,
              isBeta: false,
            ),
          ]
        : const [
            (
              backend: ServerBackend.audiobookshelf,
              title: 'Audiobookshelf',
              subtitle: 'Connect to your self-hosted Audiobookshelf server',
              icon: Icons.dns_rounded,
              isBeta: false,
            ),
            (
              backend: ServerBackend.bookorbit,
              title: 'BookOrbit',
              subtitle: 'Connect to your self-hosted BookOrbit server',
              icon: Icons.auto_stories_rounded,
              isBeta: false,
            ),
          ];

    const betaCloudItem = (
      backend: ServerBackend.onedrive,
      title: 'Microsoft OneDrive',
      subtitle: 'Stream from OneDrive with isolated cloud sync',
      icon: Icons.cloud_queue_rounded,
      isBeta: true,
    );

    Widget buildCard(({
      ServerBackend backend,
      String title,
      String subtitle,
      IconData icon,
      bool isBeta,
    }) item) {
      final accent = item.backend == ServerBackend.gdrive
          ? const Color(0xFF0F9D58)
          : item.backend == ServerBackend.mega
              ? const Color(0xFFD9272E)
              : item.backend == ServerBackend.onedrive
                  ? const Color(0xFF0078D4)
                  : cs.primary;
      return Material(
        color: cs.surface.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () {
            final picked = item.backend;
            setState(() {
              _backend = picked;
              _platformChosen = true;
              _oidcConfig = null;
              _loginError = null;
              _apiKeyController.clear();
            });
            if (!picked.isDirectCloud && _serverController.text.trim().isNotEmpty) {
              _revalidateServer();
            }
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(item.icon, color: accent, size: 22),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              item.title,
                              style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                            ),
                          ),
                          if (item.isBeta) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: cs.tertiaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                'BETA',
                                style: tt.labelSmall?.copyWith(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.5,
                                  color: cs.onTertiaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        item.subtitle,
                        style: tt.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant.withValues(alpha: 0.75),
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.5),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        for (var i = 0; i < primaryItems.length; i++) ...[
          if (i > 0) const SizedBox(height: 10),
          buildCard(primaryItems[i]),
        ],
        if (_isCloudMode) ...[
          const SizedBox(height: 10),
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _showMoreCloudPlatforms = !_showMoreCloudPlatforms),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    'More cloud providers',
                    style: tt.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _showMoreCloudPlatforms
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                  ),
                ],
              ),
            ),
          ),
          if (_showMoreCloudPlatforms) ...[
            const SizedBox(height: 6),
            buildCard(betaCloudItem),
          ],
        ],
      ],
    );
  }

  Widget _buildSavedAccounts(ColorScheme cs, TextTheme tt) {
    final accounts = UserAccountService().accounts;
    if (accounts.isEmpty) return const SizedBox.shrink();
    final l = AppLocalizations.of(context)!;

    return FadeTransition(
      opacity: _fadeAnim,
      child: Padding(
        padding: const EdgeInsets.only(top: 32),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(child: Divider(color: cs.outlineVariant.withValues(alpha: 0.15))),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Text(l.loginSavedAccounts,
                    style: tt.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant.withValues(alpha: 0.4))),
                ),
                Expanded(child: Divider(color: cs.outlineVariant.withValues(alpha: 0.15))),
              ],
            ),
            const SizedBox(height: 12),
            ...accounts.map((account) {
              final host = account.serverUrl
                  .replaceAll(RegExp(r'^https?://'), '')
                  .replaceAll(RegExp(r'/+$'), '');
              final shortUrl = account.backend.isBookOrbit
                  ? '$host - ${account.backend.displayName}'
                  : host;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  color: cs.surface.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(14),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => _quickSwitch(account),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      child: Row(
                        children: [
                          CircleAvatar(
                            radius: 18,
                            backgroundColor: cs.primary.withValues(alpha: 0.15),
                            child: Text(
                              account.username.isNotEmpty
                                  ? account.username[0].toUpperCase()
                                  : '?',
                              style: TextStyle(
                                color: cs.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(account.username,
                                  style: tt.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurface)),
                                Text(shortUrl,
                                  style: tt.labelSmall?.copyWith(
                                    color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis),
                              ],
                            ),
                          ),
                          Icon(Icons.arrow_forward_ios_rounded,
                            size: 14, color: cs.onSurfaceVariant.withValues(alpha: 0.3)),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            }),
          ],
        ),
      ),
    );
  }

  Future<void> _restoreFromBackup() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        withData: AppPlatform.lacksPhonePlugins,
      );
      if (result == null || result.files.isEmpty) return;

      final pickedFile = result.files.single;
      final bytes = pickedFile.bytes;
      final jsonStr = bytes != null
          ? utf8.decode(bytes)
          : pickedFile.path != null
              ? await File(pickedFile.path!).readAsString()
              : null;
      if (jsonStr == null) {
        if (mounted) {
          final l = AppLocalizations.of(context)!;
          showOverlayToast(context, l.loginInvalidBackupFile,
              icon: Icons.error_outline_rounded);
        }
        return;
      }
      final data = jsonDecode(jsonStr) as Map<String, dynamic>;

      if (!data.containsKey('version')) {
        if (mounted) {
          final l = AppLocalizations.of(context)!;
          showOverlayToast(context, l.loginInvalidBackupFile,
              icon: Icons.error_outline_rounded);
        }
        return;
      }

      final accounts = data['accounts'] as List<dynamic>?;
      final exportableSummaries = BackupService.describeAccounts(accounts);
      final hasAccounts = exportableSummaries.isNotEmpty;
      // A setup/login file carries an account but no settings payload, so it
      // should read as a sign-in rather than a backup restore.
      final isSetup = data['setup'] == true || (hasAccounts && data['settings'] == null);
      final firstUsername = (accounts != null && accounts.isNotEmpty)
          ? ((accounts.first as Map)['username'] as String? ?? '')
          : '';

      if (!mounted) return;
      final l = AppLocalizations.of(context)!;
      final bool? confirm;
      if (isSetup) {
        confirm = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(l.loginSignIn),
            content: Text(
              firstUsername.isNotEmpty ? l.loginSignInAs(firstUsername) : l.loginSignInToServer,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(l.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(l.loginSignIn),
              ),
            ],
          ),
        );
      } else {
        confirm = await showRestoreBackupDialog(
          context,
          data,
          title: l.loginRestoreBackupTitle,
          primaryLabel: l.loginRestore,
        );
      }

      if (confirm != true || !mounted) return;

      await applyRestoredBackupData(context, data);

      // Auto-login with the first restored account
      if (hasAccounts && mounted) {
        final restoredAccounts = UserAccountService().accounts;
        if (restoredAccounts.isNotEmpty) {
          final auth = context.read<AuthProvider>();
          await auth.switchToAccount(restoredAccounts.first);

          if (mounted) {
            final l2 = AppLocalizations.of(context)!;
            if (auth.isAuthenticated && auth.serverReachable) {
              showOverlayToast(
                context,
                isSetup
                    ? l2.loginSignedInAs(restoredAccounts.first.username)
                    : l2.loginRestoredAndSignedIn(restoredAccounts.first.username),
                icon: Icons.check_circle_outline_rounded,
              );
            } else {
              // Token expired — accounts are saved but need re-auth
              showOverlayToast(context, l2.loginSessionExpired, icon: Icons.error_outline_rounded);
              setState(() {}); // Refresh to show saved accounts list
            }
          }
        }
      } else if (mounted) {
        final l3 = AppLocalizations.of(context)!;
        showOverlayToast(context, l3.loginSettingsRestored, icon: Icons.check_circle_outline_rounded);
      }

      await SettingsSyncService().resolveSourceAfterRestore();
    } catch (e) {
      if (mounted) {
        final l4 = AppLocalizations.of(context)!;
        showOverlayToast(context, l4.loginRestoreFailed(e.toString()), icon: Icons.error_outline_rounded);
      }
    }
  }

  Future<void> _pasteLoginLink() async {
    final l = AppLocalizations.of(context)!;
    final controller = TextEditingController();
    String? errorText;
    final link = await showDialog<Uri>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          void submit() {
            final text = controller.text.trim();
            if (isLoginLink(text)) {
              Navigator.pop(dialogContext, Uri.parse(text));
            } else {
              setDialogState(() => errorText = l.setupLinkInvalid);
            }
          }

          return AlertDialog(
            title: Text(l.loginPasteLink),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.loginPasteLinkHelp),
                const SizedBox(height: 16),
                TextField(
                  key: const Key('login-link-field'),
                  controller: controller,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    hintText: 'absorb://setup/...',
                    errorText: errorText,
                    suffixIcon: IconButton(
                      tooltip: l.loginPasteLink,
                      icon: const Icon(Icons.content_paste_rounded),
                      onPressed: () async {
                        final data = await Clipboard.getData('text/plain');
                        controller.text = data?.text ?? '';
                        setDialogState(() => errorText = null);
                      },
                    ),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(l.cancel),
              ),
              FilledButton(
                key: const Key('submit-login-link'),
                onPressed: submit,
                child: Text(l.loginSignIn),
              ),
            ],
          );
        },
      ),
    );
    controller.dispose();
    if (link == null || !mounted) return;
    await handleSetupLinkLogin(context, link, customHeaders: _collectHeaders());
  }

  Future<void> _quickSwitch(SavedAccount account) async {
    if (account.token.isEmpty) {
      _setInitialHeaders(account.customHeaders);
      setState(() => _backend = account.backend);
      _prefillLogin(account.serverUrl, account.username);
      _passwordController.clear();
      _usernameFocus.unfocus();
      return;
    }
    setState(() => _isConnecting = true);

    final auth = context.read<AuthProvider>();
    await auth.switchToAccount(account);

    if (mounted) {
      setState(() => _isConnecting = false);
      if (auth.isAuthenticated && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
      // If this is the root login screen, AuthGate will react to the state change
    }
  }

  Widget _buildInputField({
    required TextEditingController controller,
    required String label,
    required ColorScheme cs,
    String? hint,
    String? helperText,
    TextInputType? keyboardType,
    TextInputAction? textInputAction,
    FocusNode? focusNode,
    Widget? prefixIcon,
    Widget? suffixIcon,
    Color? borderColor,
    String? errorText,
    bool obscureText = false,
    void Function(String)? onFieldSubmitted,
    String? Function(String?)? validator,
    Iterable<String>? autofillHints,
  }) {
    final isUrl = keyboardType == TextInputType.url;
    return TextFormField(
      controller: controller,
      focusNode: focusNode,
      keyboardType: keyboardType,
      textInputAction: textInputAction,
      obscureText: obscureText,
      autocorrect: !isUrl,
      enableSuggestions: !isUrl,
      autofillHints: autofillHints,
      onFieldSubmitted: onFieldSubmitted,
      validator: validator,
      style: TextStyle(color: cs.onSurface),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        helperText: helperText,
        helperStyle: TextStyle(color: cs.onSurfaceVariant.withValues(alpha: 0.5), fontSize: 11),
        helperMaxLines: 2,
        prefixIcon: prefixIcon,
        suffixIcon: suffixIcon,
        errorText: errorText,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.2)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(
            color: borderColor ?? cs.outlineVariant.withValues(alpha: 0.15),
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: cs.primary.withValues(alpha: 0.6), width: 1.5),
        ),
        filled: true,
        fillColor: cs.surface.withValues(alpha: 0.4),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      ),
    );
  }

  Widget _buildOidcButton(ColorScheme cs, TextTheme tt) {
    final l = AppLocalizations.of(context)!;
    return Column(
      children: [
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          height: 44,
          child: OutlinedButton.icon(
            onPressed: _isConnecting || _isOidcLoading ? null : _handleOidcLogin,
            icon: _isOidcLoading
                ? SizedBox(
                    width: 18, height: 18,
                    child: AdaptiveSpinner(strokeWidth: 2, color: cs.primary),
                  )
                : Icon(Icons.login_rounded, size: 20, color: cs.primary),
            label: Text(
              _isOidcLoading ? l.loginWaitingForSso : _oidcButtonText(l),
              style: tt.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
                color: cs.primary,
              ),
            ),
            style: OutlinedButton.styleFrom(
              side: BorderSide(color: cs.primary.withValues(alpha: 0.3)),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          _backend.isBookOrbit ? l.loginRedirectUriBookOrbit : l.loginRedirectUri,
          style: tt.labelSmall?.copyWith(
            color: cs.onSurfaceVariant.withValues(alpha: 0.4),
            letterSpacing: 0.3,
          ),
        ),
      ],
    );
  }

  Widget _buildCredentialFields(ColorScheme cs, TextTheme tt) {
    final l = AppLocalizations.of(context)!;
    final usingApiKey = _apiKeyController.text.trim().isNotEmpty;
    return AutofillGroup(
      child: Column(
      children: [
        const SizedBox(height: 16),

        // Login error message
        if (_loginError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: cs.error.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: cs.error.withValues(alpha: 0.3)),
              ),
              child: Row(
                children: [
                  Icon(Icons.warning_amber_rounded, size: 18, color: cs.error),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _loginError!,
                      style: tt.bodySmall?.copyWith(color: cs.error),
                    ),
                  ),
                ],
              ),
            ),
          ),

        if (!usingApiKey) ...[
          // Username
          _buildInputField(
            controller: _usernameController,
            focusNode: _usernameFocus,
            label: l.loginUsername,
            cs: cs,
            textInputAction: TextInputAction.next,
            autofillHints: const [AutofillHints.username],
            prefixIcon: Icon(Icons.person_outline_rounded, size: 20,
              color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
            validator: (v) {
              if (v == null || v.trim().isEmpty) {
                return l.loginUsernameRequired;
              }
              return null;
            },
          ),
          const SizedBox(height: 14),

          // Password
          _buildInputField(
            controller: _passwordController,
            label: l.loginPassword,
            cs: cs,
            obscureText: _obscurePassword,
            textInputAction: TextInputAction.done,
            autofillHints: const [AutofillHints.password],
            onFieldSubmitted: (_) => _handleLogin(),
            prefixIcon: Icon(Icons.lock_outline_rounded, size: 20,
              color: cs.onSurfaceVariant.withValues(alpha: 0.5)),
            suffixIcon: IconButton(
              icon: Icon(
                _obscurePassword
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 20,
                color: cs.onSurfaceVariant.withValues(alpha: 0.5),
              ),
              onPressed: () {
                setState(() => _obscurePassword = !_obscurePassword);
              },
            ),
            // No validator — ABS allows passwordless accounts
          ),
          if (_canOfferPasswordReset)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: _forgotPassword,
                child: Text(l.boForgotLink),
              ),
            ),
        ],
        const SizedBox(height: 24),

        // Sign In button
        SizedBox(
          width: double.infinity,
          height: 52,
          child: FilledButton(
            onPressed: _isConnecting || _isOidcLoading ? null : _handleLogin,
            style: FilledButton.styleFrom(
              backgroundColor: cs.primary,
              foregroundColor: cs.onPrimary,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              elevation: 0,
            ),
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              child: _isConnecting
                  ? SizedBox(
                      key: const ValueKey('loading'),
                      width: 22,
                      height: 22,
                      child: AdaptiveSpinner(
                        strokeWidth: 2.5,
                        color: cs.onPrimary,
                      ),
                    )
                  : Text(
                      l.loginSignIn,
                      key: const ValueKey('text'),
                      style: tt.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: cs.onPrimary,
                      ),
                    ),
            ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 350),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: !AppPlatform.lacksPhonePlugins &&
                  _serverValid && _oidcConfig != null && _oidcConfig!.enabled
              ? _buildOidcButton(cs, tt)
              : const SizedBox.shrink(),
        ),


      ],
      ),
    );
  }

  SavedAccount? _existingDirectCloudAccount(ServerBackend backend) {
    for (final a in UserAccountService().accounts) {
      if (backend == ServerBackend.gdrive &&
          (a.backend.isGDrive || a.serverUrl.startsWith('gdrive://'))) {
        return a;
      }
      if (backend == ServerBackend.mega &&
          (a.backend.isMega || a.serverUrl.startsWith('mega://'))) {
        return a;
      }
      if (backend == ServerBackend.onedrive &&
          (a.backend.isOneDrive || a.serverUrl.startsWith('onedrive://'))) {
        return a;
      }
    }
    return null;
  }

  Widget _buildAlreadySignedInCloudCard(
    ColorScheme cs,
    TextTheme tt, {
    required String providerName,
    required SavedAccount account,
  }) {
    final email = account.serverUrl
        .replaceFirst(RegExp(r'^(gdrive|mega|onedrive)://', caseSensitive: false), '')
        .replaceAll(RegExp(r'/+$'), '');
    final display = (email.isNotEmpty && email != 'direct')
        ? email
        : account.username;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.primaryContainer.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.primary.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.check_circle_rounded, size: 18, color: cs.primary),
              const SizedBox(width: 8),
              Text(
                'Already logged in',
                style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SizedBox(
            width: double.infinity,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                display,
                maxLines: 1,
                softWrap: false,
                style: tt.bodyMedium?.copyWith(
                  color: cs.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Sign out first to sign in with a different $providerName account.',
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildGDriveSection(ColorScheme cs, TextTheme tt) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          Icon(Icons.add_to_drive_rounded, size: 48, color: const Color(0xFF0F9D58)),
          const SizedBox(height: 12),
          Text(
            'Google Drive Library',
            style: tt.titleMedium?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            'Stream audiobooks directly from your Google Drive without running a local server.\n'
            'Books organized in <Author>/<Title> folders are scanned and synced automatically.',
            textAlign: TextAlign.center,
            style: tt.bodySmall?.copyWith(
              color: cs.onSurfaceVariant.withValues(alpha: 0.8),
              height: 1.4,
            ),
          ),
          const SizedBox(height: 20),
          if (_existingDirectCloudAccount(ServerBackend.gdrive) != null)
            _buildAlreadySignedInCloudCard(
              cs,
              tt,
              providerName: 'Google Drive',
              account: _existingDirectCloudAccount(ServerBackend.gdrive)!,
            )
          else if (_isConnecting)
            const SizedBox(
              width: 32,
              height: 32,
              child: AdaptiveSpinner(strokeWidth: 2.5),
            )
          else
            SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton.icon(
                icon: const Icon(Icons.login_rounded),
                label: const Text('Sign in with Google'),
                style: FilledButton.styleFrom(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                onPressed: _loginGDrive,
              ),
            ),
          if (_loginError != null) ...[
            const SizedBox(height: 12),
            Text(
              _loginError!,
              style: TextStyle(color: cs.error, fontSize: 12),
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _loginGDrive() async {
    setState(() {
      _isConnecting = true;
      _loginError = null;
    });

    try {
      final success = await context.read<AuthProvider>().loginWithGDrive(
            l: AppLocalizations.of(context),
          );

      if (mounted) {
        setState(() {
          _isConnecting = false;
          if (!success) {
            _loginError = context.read<AuthProvider>().errorMessage ??
                'Failed to sign in to Google Drive';
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isConnecting = false;
          _loginError = 'Google Sign-In failed: $e';
        });
      }
    }
  }

  Widget _buildMegaSection(ColorScheme cs, TextTheme tt) {
    const megaRed = Color(0xFFD9272E);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          const Icon(Icons.cloud_circle_rounded, size: 48, color: megaRed),
          const SizedBox(height: 12),
          Text(
            'MEGA Cloud Storage',
            style: tt.titleMedium?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            'Stream audiobooks directly from your MEGA account with client-side zero-knowledge encryption.\n'
            '20 GB to 50 GB free cloud storage without running a local server.',
            textAlign: TextAlign.center,
            style: tt.bodySmall?.copyWith(
              color: cs.onSurfaceVariant.withValues(alpha: 0.8),
              height: 1.4,
            ),
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _megaEmailController,
            keyboardType: TextInputType.emailAddress,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              labelText: 'MEGA Email',
              hintText: 'user@example.com',
              prefixIcon: const Icon(Icons.email_outlined),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              filled: true,
              fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _megaPasswordController,
            obscureText: _megaObscurePassword,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _loginMega(),
            decoration: InputDecoration(
              labelText: 'MEGA Password',
              prefixIcon: const Icon(Icons.lock_outline_rounded),
              suffixIcon: IconButton(
                icon: Icon(
                  _megaObscurePassword ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                ),
                onPressed: () => setState(() => _megaObscurePassword = !_megaObscurePassword),
              ),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              filled: true,
              fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
            ),
          ),
          const SizedBox(height: 20),
          if (_existingDirectCloudAccount(ServerBackend.mega) != null)
            _buildAlreadySignedInCloudCard(
              cs,
              tt,
              providerName: 'MEGA',
              account: _existingDirectCloudAccount(ServerBackend.mega)!,
            )
          else if (_isConnecting)
            const SizedBox(
              width: 32,
              height: 32,
              child: AdaptiveSpinner(strokeWidth: 2.5),
            )
          else
            SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton.icon(
                icon: const Icon(Icons.login_rounded),
                label: const Text('Sign in with MEGA'),
                style: FilledButton.styleFrom(
                  backgroundColor: megaRed,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                onPressed: _loginMega,
              ),
            ),
          if (_loginError != null) ...[
            const SizedBox(height: 12),
            Text(
              _loginError!,
              style: TextStyle(color: cs.error, fontSize: 12),
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _loginMega() async {
    final email = _megaEmailController.text.trim();
    final password = _megaPasswordController.text;

    if (email.isEmpty || password.isEmpty) {
      setState(() {
        _loginError = 'Please enter your MEGA email and password';
      });
      return;
    }

    setState(() {
      _isConnecting = true;
      _loginError = null;
    });

    try {
      final success = await context.read<AuthProvider>().loginWithMega(
            email: email,
            password: password,
            l: AppLocalizations.of(context),
          );

      if (mounted) {
        setState(() {
          _isConnecting = false;
          if (!success) {
            _loginError = context.read<AuthProvider>().errorMessage ??
                'Failed to sign in to MEGA';
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isConnecting = false;
          _loginError = 'MEGA login failed: $e';
        });
      }
    }
  }

  Widget _buildOneDriveSection(ColorScheme cs, TextTheme tt) {
    const msBlue = Color(0xFF0078D4);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          const Icon(Icons.cloud_queue_rounded, size: 48, color: msBlue),
          const SizedBox(height: 12),
          Text(
            'Microsoft OneDrive',
            style: tt.titleMedium?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Text(
            'Stream audiobooks directly from your Microsoft OneDrive without running a server.\n'
            '5 GB free to 1 TB+ cloud storage with instant multi-chapter playback.',
            textAlign: TextAlign.center,
            style: tt.bodySmall?.copyWith(
              color: cs.onSurfaceVariant.withValues(alpha: 0.8),
              height: 1.4,
            ),
          ),
          const SizedBox(height: 18),
          if (!_showOneDriveTokenInput) ...[
            TextField(
              controller: _oneDriveClientIdController,
              decoration: InputDecoration(
                labelText: 'Azure / Microsoft App (Client) ID',
                hintText: 'e.g. 12345678-abcd-1234-abcd-123456789abc',
                prefixIcon: const Icon(Icons.key_outlined, size: 20),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.help_outline_rounded),
                  tooltip: 'How to get a Client ID',
                  onPressed: _showOneDriveHelpDialog,
                ),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                filled: true,
                fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                isDense: true,
              ),
              onChanged: (val) {
                OneDriveClient.instance.setCustomClientId(val.trim());
              },
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    'Free App ID required for 3rd-party OneDrive access',
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                    ),
                  ),
                ),
                InkWell(
                  onTap: _showOneDriveHelpDialog,
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      'Setup Guide (1 min)',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: cs.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            if (_existingDirectCloudAccount(ServerBackend.onedrive) != null)
              _buildAlreadySignedInCloudCard(
                cs,
                tt,
                providerName: 'OneDrive',
                account: _existingDirectCloudAccount(ServerBackend.onedrive)!,
              )
            else if (_isConnecting)
              const SizedBox(
                width: 32,
                height: 32,
                child: AdaptiveSpinner(strokeWidth: 2.5),
              )
            else
              SizedBox(
                width: double.infinity,
                height: 48,
                child: FilledButton.icon(
                  icon: const Icon(Icons.login_rounded),
                  label: const Text('Sign in with Microsoft'),
                  style: FilledButton.styleFrom(
                    backgroundColor: msBlue,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: _loginOneDriveDeviceCode,
                ),
              ),
            const SizedBox(height: 12),
            TextButton(
              onPressed: () => setState(() => _showOneDriveTokenInput = true),
              child: Text(
                'Enter Access Token manually',
                style: TextStyle(fontSize: 12, color: cs.primary),
              ),
            ),
          ] else ...[
            TextField(
              controller: _oneDriveTokenController,
              maxLines: 2,
              decoration: InputDecoration(
                labelText: 'OneDrive Access Token / JSON',
                hintText: 'Paste Bearer token or OAuth JSON here',
                prefixIcon: const Icon(Icons.key_rounded),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                filled: true,
                fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.5),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => setState(() => _showOneDriveTokenInput = false),
                    child: const Text('Back'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: FilledButton(
                    style: FilledButton.styleFrom(backgroundColor: msBlue),
                    onPressed: _loginOneDriveManualToken,
                    child: const Text('Sign In with Token'),
                  ),
                ),
              ],
            ),
          ],
          if (_loginError != null) ...[
            const SizedBox(height: 12),
            Text(
              _loginError!,
              style: TextStyle(color: cs.error, fontSize: 12),
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    );
  }

  void _showOneDriveHelpDialog() {
    showDialog(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final tt = Theme.of(ctx).textTheme;
        return AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.cloud_sync_rounded, color: Color(0xFF0078D4)),
              SizedBox(width: 8),
              Expanded(child: Text('Microsoft App ID Setup')),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Why is this required?',
                  style: tt.labelLarge?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(
                  'Microsoft\'s security policies prohibit end users from granting consent to first-party Microsoft App IDs (like Office). Any 3rd-party player or tool (like rclone or MyAbsorb) requires a free Application (Client) ID from your Microsoft account.',
                  style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 14),
                Text(
                  'Free 1-Minute Setup Guide:',
                  style: tt.labelLarge?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                const Text(
                  '1. Open portal.azure.com or entra.microsoft.com\n'
                  '2. Go to "App registrations" → "New registration"\n'
                  '3. Set Name: "MyAbsorb"\n'
                  '4. Supported accounts: select "Accounts in any organizational directory and personal Microsoft accounts"\n'
                  '5. In Authentication → Advanced settings:\n'
                  '   Set "Allow public client flows" to YES\n'
                  '6. In API permissions → Microsoft Graph → Delegated:\n'
                  '   Add "Files.ReadWrite" and "offline_access"\n'
                  '7. Copy the "Application (client) ID" from Overview and paste it here.',
                  style: TextStyle(fontSize: 12, height: 1.5),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF0078D4),
                      side: const BorderSide(color: Color(0xFF0078D4)),
                    ),
                    icon: const Icon(Icons.open_in_new_rounded, size: 16),
                    label: const Text('Open Azure App Registrations'),
                    onPressed: () {
                      launchUrl(
                        Uri.parse('https://portal.azure.com/#view/Microsoft_AAD_RegisteredApps/ApplicationsListBlade'),
                        mode: LaunchMode.externalApplication,
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _loginOneDriveDeviceCode() async {
    final clientId = _oneDriveClientIdController.text.trim();
    if (clientId.isEmpty) {
      setState(() {
        _isConnecting = false;
        _loginError = 'Please enter your Azure / Microsoft App (Client) ID.\nTap "Setup Guide" for quick 1-minute steps.';
      });
      _showOneDriveHelpDialog();
      return;
    }

    setState(() {
      _isConnecting = true;
      _loginError = null;
    });

    try {
      await OneDriveClient.instance.setCustomClientId(clientId);
      final deviceCode = await OneDriveClient.instance.initiateDeviceCode();
      if (deviceCode == null) {
        if (mounted) {
          setState(() {
            _isConnecting = false;
            _loginError = OneDriveClient.instance.lastAuthError ??
                'Failed to initiate Microsoft sign-in. Check your Client ID.';
          });
        }
        return;
      }

      if (!mounted) return;

      // Show dialog with user code
      final bool? proceed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          final cs = Theme.of(ctx).colorScheme;
          return AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.lock_clock_rounded, color: Color(0xFF0078D4)),
                SizedBox(width: 8),
                Text('Microsoft Sign-In'),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '1. Copy the code below.\n2. Open Microsoft sign-in page.\n3. Paste the code to link your OneDrive account.',
                  style: TextStyle(fontSize: 13, height: 1.4),
                ),
                const SizedBox(height: 16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: cs.primary.withValues(alpha: 0.3)),
                  ),
                  child: Center(
                    child: SelectableText(
                      deviceCode.userCode,
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 2.0,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(backgroundColor: const Color(0xFF0078D4)),
                    icon: const Icon(Icons.open_in_browser_rounded),
                    label: const Text('Copy Code & Open Browser'),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: deviceCode.userCode));
                      await launchUrl(
                        Uri.parse(deviceCode.verificationUri),
                        mode: LaunchMode.externalApplication,
                      );
                    },
                  ),
                ),
                const SizedBox(height: 8),
                const Center(
                  child: Text(
                    'Waiting for approval in browser...',
                    style: TextStyle(fontSize: 11, fontStyle: FontStyle.italic),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Cancel'),
              ),
            ],
          );
        },
      );

      if (proceed == false) {
        setState(() => _isConnecting = false);
        return;
      }

      // Background poll
      final polled = await OneDriveClient.instance.pollDeviceCode(deviceCode);
      if (polled) {
        final success = await context.read<AuthProvider>().loginWithOneDrive(
              l: AppLocalizations.of(context),
            );
        if (mounted) {
          setState(() {
            _isConnecting = false;
            if (!success) {
              _loginError = context.read<AuthProvider>().errorMessage ??
                  'Failed to finish OneDrive login';
            }
          });
        }
      } else {
        if (mounted) {
          setState(() {
            _isConnecting = false;
            _loginError = 'Device code authorization expired or was cancelled';
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isConnecting = false;
          _loginError = 'OneDrive login error: $e';
        });
      }
    }
  }

  Future<void> _loginOneDriveManualToken() async {
    final raw = _oneDriveTokenController.text.trim();
    if (raw.isEmpty) {
      setState(() => _loginError = 'Please enter an access token or OAuth JSON');
      return;
    }

    setState(() {
      _isConnecting = true;
      _loginError = null;
    });

    String token = raw;
    String? refreshToken;
    int? expiresIn;

    if (raw.startsWith('{') && raw.endsWith('}')) {
      try {
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        token = (decoded['access_token'] ?? decoded['accessToken'] ?? '').toString();
        refreshToken = (decoded['refresh_token'] ?? decoded['refreshToken'])?.toString();
        expiresIn = (decoded['expires_in'] as num?)?.toInt();
      } catch (_) {}
    }

    try {
      final success = await context.read<AuthProvider>().loginWithOneDrive(
            accessToken: token,
            refreshToken: refreshToken,
            expiresIn: expiresIn,
            l: AppLocalizations.of(context),
          );

      if (mounted) {
        setState(() {
          _isConnecting = false;
          if (!success) {
            _loginError = context.read<AuthProvider>().errorMessage ??
                'Invalid OneDrive access token';
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isConnecting = false;
          _loginError = 'OneDrive token login error: $e';
        });
      }
    }
  }
}

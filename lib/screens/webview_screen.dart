import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart' as launcher;
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

class WebViewScreen extends StatefulWidget {
  const WebViewScreen({super.key});

  static const String url = 'https://client.starunitydevelopment.com/';

  /// The host that should stay inside the WebView. Everything else opens in
  /// the device's external browser.
  static const String internalHost = 'client.starunitydevelopment.com';

  @override
  State<WebViewScreen> createState() => _WebViewScreenState();
}

class _WebViewScreenState extends State<WebViewScreen> {
  late final WebViewController _controller;
  bool _isLoading = true;
  bool _hasError = false;

  @override
  void initState() {
    super.initState();

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            // Downloadable resources are handled by us (with cookies), not
            // navigated to.
            if (_isDownloadUrl(request.url)) {
              _handleDownload(request.url);
              return NavigationDecision.prevent;
            }
            // External hosts open in the browser; our own host stays here.
            if (_isExternalUrl(request.url)) {
              _openInBrowser(request.url);
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onPageStarted: (_) {
            if (mounted) {
              setState(() {
                _isLoading = true;
                _hasError = false;
              });
            }
          },
          onPageFinished: (_) {
            if (mounted) setState(() => _isLoading = false);
          },
          onWebResourceError: (error) {
            // Only main-frame failures count as a real load error.
            if (error.isForMainFrame == false) return;
            if (mounted) {
              setState(() {
                _isLoading = false;
                _hasError = true;
              });
            }
          },
        ),
      )
      ..loadRequest(Uri.parse(WebViewScreen.url));

    // Android-specific: wire up file upload (<input type="file">).
    final platform = _controller.platform;
    if (platform is AndroidWebViewController) {
      platform.setOnShowFileSelector(_onShowFileSelector);
    }
  }

  // ---------------------------------------------------------------------------
  // Upload: <input type="file"> -> camera / gallery / files
  // ---------------------------------------------------------------------------

  Future<List<String>> _onShowFileSelector(FileSelectorParams params) async {
    final source = await showModalBottomSheet<_UploadSource>(
      context: context,
      builder: (context) => const _UploadSheet(),
    );
    if (source == null) return <String>[];

    try {
      final picker = ImagePicker();
      final XFile? picked = switch (source) {
        _UploadSource.camera =>
          await picker.pickImage(source: ImageSource.camera),
        _UploadSource.gallery =>
          await picker.pickImage(source: ImageSource.gallery),
      };
      return picked == null ? <String>[] : <String>[_toFileUri(picked.path)];
    } catch (_) {
      return <String>[];
    }
  }

  String _toFileUri(String path) => Uri.file(path).toString();

  // ---------------------------------------------------------------------------
  // Download: fetch with WebView cookies, save to Downloads, notify
  // ---------------------------------------------------------------------------

  /// Heuristic: links ending in common downloadable extensions are treated
  /// as downloads rather than in-page navigations.
  static const _downloadExtensions = <String>[
    '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx',
    '.zip', '.rar', '.7z', '.csv', '.txt', '.apk', '.mp3', '.mp4',
    '.png', '.jpg', '.jpeg',
  ];

  bool _isDownloadUrl(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    return _downloadExtensions.any(path.endsWith);
  }

  Future<void> _handleDownload(String url) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      if (!await _ensureStoragePermission()) {
        messenger.showSnackBar(
          const SnackBar(content: Text('Storage permission denied')),
        );
        return;
      }
      messenger.showSnackBar(const SnackBar(content: Text('Downloading…')));

      // Include the WebView's cookies so authenticated ERP files download.
      final cookieHeader = await _currentCookies();

      final client = HttpClient();
      final request = await client.getUrl(Uri.parse(url));
      if (cookieHeader.isNotEmpty) {
        request.headers.set(HttpHeaders.cookieHeader, cookieHeader);
      }
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) {
        client.close();
        if (!mounted) return;
        messenger.showSnackBar(
          SnackBar(content: Text('Download failed (${response.statusCode})')),
        );
        return;
      }

      final fileName = _resolveFileName(url);
      final savePath = await _downloadFilePath(fileName);
      await response.pipe(File(savePath).openWrite());
      client.close();

      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(content: Text('Downloaded: $fileName')),
      );
    } catch (_) {
      if (!mounted) return;
      messenger.showSnackBar(
        const SnackBar(content: Text('Download failed')),
      );
    }
  }

  /// Reads the current page's cookies via JavaScript. webview_flutter has no
  /// direct cookie-getter, but `document.cookie` returns the session cookies
  /// the ERP set, which is what authenticated downloads need.
  Future<String> _currentCookies() async {
    try {
      final result =
          await _controller.runJavaScriptReturningResult('document.cookie');
      var cookies = result.toString();
      // Some platforms wrap the JS string result in extra quotes.
      if (cookies.startsWith('"') && cookies.endsWith('"')) {
        cookies = cookies.substring(1, cookies.length - 1);
      }
      return cookies;
    } catch (_) {
      return '';
    }
  }

  Future<String> _downloadFilePath(String fileName) async {
    if (Platform.isAndroid) {
      const downloads = '/storage/emulated/0/Download';
      if (await Directory(downloads).exists()) {
        return '$downloads/$fileName';
      }
    }
    final dir = await getApplicationDocumentsDirectory();
    return '${dir.path}/$fileName';
  }

  String _resolveFileName(String url) {
    final segments = Uri.parse(url).pathSegments;
    if (segments.isNotEmpty && segments.last.isNotEmpty) {
      return segments.last;
    }
    return 'download_${DateTime.now().millisecondsSinceEpoch}';
  }

  Future<bool> _ensureStoragePermission() async {
    if (!Platform.isAndroid) return true;
    final status = await Permission.storage.request();
    // On Android 13+ the legacy storage permission no longer applies; allow
    // the write to the public Downloads dir to proceed regardless.
    return status.isGranted || status.isPermanentlyDenied || status.isDenied;
  }

  // ---------------------------------------------------------------------------
  // Link routing
  // ---------------------------------------------------------------------------

  bool _isExternalUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return false;
    if (uri.scheme != 'http' && uri.scheme != 'https') return true;
    return uri.host.toLowerCase() != WebViewScreen.internalHost;
  }

  Future<void> _openInBrowser(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    await launcher.launchUrl(
      uri,
      mode: launcher.LaunchMode.externalApplication,
    );
  }

  void _reload() {
    setState(() {
      _isLoading = true;
      _hasError = false;
    });
    _controller.loadRequest(Uri.parse(WebViewScreen.url));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) async {
            if (didPop) return;
            if (await _controller.canGoBack()) {
              _controller.goBack();
            } else {
              SystemNavigator.pop();
            }
          },
          child: Stack(
            children: [
              if (!_hasError) WebViewWidget(controller: _controller),
              if (_hasError) _ErrorView(onRetry: _reload),
              if (_isLoading && !_hasError)
                const Center(child: CircularProgressIndicator()),
            ],
          ),
        ),
      ),
    );
  }
}

enum _UploadSource { camera, gallery }

class _UploadSheet extends StatelessWidget {
  const _UploadSheet();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.camera_alt),
            title: const Text('Camera'),
            onTap: () => Navigator.pop(context, _UploadSource.camera),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library),
            title: const Text('Gallery'),
            onTap: () => Navigator.pop(context, _UploadSource.gallery),
          ),
        ],
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.wifi_off, size: 64, color: Colors.grey),
          const SizedBox(height: 16),
          const Text(
            'No internet connection',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          const Text(
            'Please check your connection and try again.',
            style: TextStyle(color: Colors.grey),
          ),
          const SizedBox(height: 24),
          ElevatedButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: const Text('Retry'),
          ),
        ],
      ),
    );
  }
}

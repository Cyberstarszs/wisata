import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'api.dart';
import 'design.dart';

class ValidationPage extends StatefulWidget {
  const ValidationPage(this.api, {super.key, this.active = true});
  final Api api;
  final bool active;
  @override
  State<ValidationPage> createState() => _ValidationPageState();
}

class _ValidationPageState extends State<ValidationPage> {
  final code = TextEditingController();
  late final MobileScannerController cameraController = MobileScannerController(
    autoStart: false,
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.normal,
    // A short throttle keeps the live preview smooth on the terminal's
    // low-memory Android hardware while still checking several frames/sec.
    detectionTimeoutMs: 120,
    autoZoom: false,
  );
  Ticket? ticket;
  String? token;
  String? attempt;
  Failure? error;
  bool allPresent = false;
  bool busy = false;
  bool checkFirst = false;
  bool admittedHere = false;
  bool processingScan = false;
  bool get cameraAvailable =>
      kIsWeb || defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => syncCamera());
  }

  @override
  void didUpdateWidget(covariant ValidationPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active != oldWidget.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) => syncCamera());
    }
  }

  void syncCamera() {
    if (!mounted || !cameraAvailable) return;
    if (widget.active && ticket == null) {
      cameraController.start();
    } else {
      cameraController.stop();
    }
  }

  @override
  void dispose() {
    code.dispose();
    cameraController.dispose();
    super.dispose();
  }

  void reset() {
    code.clear();
    setState(() {
      ticket = null;
      token = null;
      attempt = null;
      error = null;
      allPresent = false;
      checkFirst = false;
      admittedHere = false;
    });
    if (widget.active && cameraAvailable) cameraController.start();
  }

  Future<void> inspect(String value) async {
    if (busy || value.trim().isEmpty || widget.api.offlineMode) return;
    setState(() {
      busy = true;
      error = null;
      ticket = null;
      allPresent = false;
      admittedHere = false;
    });
    try {
      final result = await widget.api.check(value.trim());
      if (!mounted) return;
      setState(() {
        ticket = result;
        token = value.trim();
        attempt = requestId();
        checkFirst = false;
      });
    } on Failure catch (failure) {
      if (mounted) setState(() => error = failure);
    } finally {
      if (mounted) setState(() => busy = false);
      if (mounted && ticket == null && widget.active && cameraAvailable) {
        cameraController.start();
      }
    }
  }

  Future<void> admit() async {
    if (busy ||
        widget.api.offlineMode ||
        !allPresent ||
        token == null ||
        attempt == null) {
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      // Retrying the same confirmation never creates a second admission.
      final result = await widget.api.admit(token!, attempt!);
      if (mounted) {
        final admittedCount = result.quantity;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('Validasi berhasil · $admittedCount orang'),
              duration: const Duration(seconds: 2),
            ),
          );
        reset();
      }
    } on Failure catch (failure) {
      if (mounted) {
        setState(() {
          error = failure;
          checkFirst = failure.uncertain;
          if (failure.code == 'already_used') allPresent = false;
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> scanNext() async {
    reset();
  }

  Future<void> detect(BarcodeCapture capture) async {
    if (processingScan || busy || ticket != null) return;
    final value = capture.barcodes.firstOrNull?.rawValue;
    if (value == null || value.isEmpty) return;
    processingScan = true;
    await cameraController.stop();
    if (!mounted) return;
    code.text = value;
    await inspect(value);
    processingScan = false;
  }

  @override
  Widget build(BuildContext context) {
    final current = ticket;
    final alreadyUsed =
        (current?.usedAt != null && !admittedHere) ||
        error?.code == 'already_used';
    final split = current != null;
    return PageBody(
      title: admittedHere
          ? 'Validasi berhasil'
          : alreadyUsed
          ? 'Tiket sudah digunakan'
          : split
          ? 'Periksa rombongan'
          : 'Scan tiket',
      showHeader: false,
      subtitle: current == null
          ? 'Pintu Utama · Petugas validasi'
          : '${current.number} · Pintu Utama',
      footer: ActionButton(
        busy
            ? 'Menunggu server…'
            : alreadyUsed || admittedHere
            ? 'Scan tiket berikutnya'
            : checkFirst
            ? 'Cek konfirmasi yang sama'
            : split
            ? 'Konfirmasi ${current.quantity} orang masuk'
            : 'Periksa tiket',
        busy
            ? null
            : alreadyUsed || admittedHere
            ? scanNext
            : split
            ? (allPresent ? admit : null)
            : (code.text.trim().isEmpty ? null : () => inspect(code.text)),
      ),
      children: [
        if (!split) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: SizedBox(
              height: 238,
              child: cameraAvailable
                  ? MobileScanner(
                      controller: cameraController,
                      onDetect: detect,
                      errorBuilder: (context, error) => Center(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Notice(
                            'Kamera tidak tersedia',
                            'Periksa izin kamera atau gunakan scanner QR eksternal.',
                            kind: 'warning',
                          ),
                        ),
                      ),
                    )
                  : const ColoredBox(
                      color: Color(0xffe8f1f5),
                      child: Center(
                        child: Icon(
                          Icons.qr_code_scanner_rounded,
                          size: 64,
                          color: muted,
                        ),
                      ),
                    ),
            ),
          ),
          const Notice(
            'Satu QR untuk satu rombongan',
            'Server memeriksa tiket, lalu petugas memastikan seluruh anggota hadir.',
          ),
          TextField(
            controller: code,
            enabled: !busy,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: 'Data QR dari scanner',
              hintText: 'Pindai dengan scanner eksternal atau tempel data QR',
            ),
            onSubmitted: inspect,
            onChanged: (_) => setState(() {}),
          ),
        ] else if (alreadyUsed)
          Notice(
            'Tiket ditolak',
            current.usedAt != null
                ? 'Tiket divalidasi ${timeWib(current.usedAt!)}. Masuk kembali memerlukan tiket baru.'
                : 'Tiket digunakan lebih dulu. Tidak ada penambahan jumlah orang.',
            kind: 'error',
          )
        else ...[
          Amount(
            admittedHere ? 'Tiket tervalidasi' : 'Tiket sah · Belum digunakan',
            '${current.quantity} orang',
            admittedHere
                ? timeWib(current.usedAt!)
                : 'Pemeriksaan QR belum mencatat orang masuk',
          ),
          if (!admittedHere) ...[
            const Notice(
              'Pastikan rombongan lengkap',
              'Tidak ada validasi sebagian. Jika rombongan belum lengkap, kembali tanpa mengonfirmasi.',
              kind: 'plain',
            ),
            Panel(
              outline: true,
              child: CheckboxListTile(
                title: Text('Seluruh ${current.quantity} orang hadir'),
                value: allPresent,
                onChanged: busy || checkFirst
                    ? null
                    : (value) => setState(() => allPresent = value ?? false),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
              ),
            ),
            if (!checkFirst)
              ActionButton(
                'Batal · rombongan belum lengkap',
                busy ? null : reset,
                secondary: true,
              ),
          ],
        ],
        if (error != null && !alreadyUsed)
          Notice(
            checkFirst
                ? 'Hasil validasi belum diketahui'
                : 'Tidak dapat melanjutkan',
            checkFirst
                ? 'Jangan izinkan rombongan masuk. Periksa konfirmasi yang sama setelah LAN kembali.'
                : error!.message,
            kind: checkFirst ? 'warning' : 'error',
          ),
        if (busy) const LinearProgressIndicator(),
      ],
    );
  }
}

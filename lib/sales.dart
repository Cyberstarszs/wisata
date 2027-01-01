import 'dart:async';
import 'dart:convert';

import 'package:file_saver/file_saver.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'api.dart';
import 'design.dart';

const _innerPrinterChannel = MethodChannel('id.wisata/inner_printer');

Future<bool> _printWithInnerPrinter(pw.Document document) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;

  final pdfBytes = await document.save();
  final pages = await Printing.raster(pdfBytes, dpi: 203).toList();
  if (pages.length != 1) {
    throw StateError('Struk harus terdiri dari satu halaman.');
  }

  try {
    final sent = await _innerPrinterChannel.invokeMethod<bool>(
      'printBitmap',
      await pages.single.toPng(),
    );
    return sent == true;
  } on PlatformException catch (error) {
    if (error.code == 'inner_printer_unavailable') return false;
    rethrow;
  }
}

Future<bool> printShiftSummary(Json report) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
  String stamp(Object? value) => value is String ? timeWib(value) : '—';
  try {
    return await _innerPrinterChannel.invokeMethod<bool>('printShiftSummary', {
          'id': report['id']?.toString() ?? '—',
          'station': report['station']?.toString() ?? 'Loket',
          'cashier': report['cashier']?.toString() ?? '—',
          'openedAt': stamp(report['openedAt']),
          'closedAt': stamp(report['closedAt']),
          'openingCash': rupiah(report['openingCash'] as int? ?? 0),
          'expectedCash': rupiah(report['expectedClosingCash'] as int? ?? 0),
          'closingCash': rupiah(report['closingCash'] as int? ?? 0),
          'variance': rupiah(report['closingVariance'] as int? ?? 0),
          'sales': '${report['paidSales'] as int? ?? 0}',
          'tickets': '${report['ticketCount'] as int? ?? 0}',
          'cashIncome': rupiah(report['cashIncome'] as int? ?? 0),
          'qrisIncome': rupiah(report['qrisIncome'] as int? ?? 0),
          'transferIncome': rupiah(report['transferIncome'] as int? ?? 0),
          'totalIncome': rupiah(report['totalIncome'] as int? ?? 0),
        }) ==
        true;
  } on PlatformException {
    return false;
  }
}

Future<bool> _printNativeReceipt(
  Json order,
  List<Ticket> tickets, {
  bool reprint = false,
}) async {
  if (kIsWeb ||
      defaultTargetPlatform != TargetPlatform.android ||
      tickets.isEmpty) {
    return false;
  }
  final first = tickets.first;
  final qrisAmount = first.data['qrisAmount'];
  try {
    return await _innerPrinterChannel.invokeMethod<bool>('printReceipt', {
          'siteName': first.data['siteName'] as String? ?? 'Tiket Wisata',
          'siteAddress': first.data['siteAddress'] as String? ?? '',
          'orderNo': order['orderNo']?.toString() ?? '',
          'createdAt': timeWib(first.createdAt),
          'tickets': [
            for (final ticket in tickets)
              {
                'category': ticket.category ?? 'Tiket masuk',
                'quantity': ticket.quantity,
                'unit': ticket.unit,
                'unitPrice': rupiah(ticket.unitPrice),
                'total': rupiah(ticket.total),
                'number': ticket.number,
                'token': ticket.token ?? '',
              },
          ],
          'total': rupiah(
            tickets.fold<int>(0, (sum, ticket) => sum + ticket.total),
          ),
          'methodLabel': first.methodLabel,
          'qrisAmount': qrisAmount is int ? rupiah(qrisAmount) : '',
          'receivedTotal': order['receivedTotal'] is int
              ? rupiah(order['receivedTotal'] as int)
              : '',
          'change': order['change'] is int
              ? rupiah(order['change'] as int)
              : '',
          'reprint': reprint,
        }) ==
        true;
  } on PlatformException catch (error) {
    if (error.code == 'inner_printer_unavailable') return false;
    rethrow;
  }
}

List<int> _cashSuggestions(int total) {
  if (total <= 0) return const [];
  final amounts = <int>{total};
  for (final denomination in const [10000, 20000, 50000, 100000, 200000]) {
    amounts.add(((total + denomination - 1) ~/ denomination) * denomination);
  }
  var next = ((total + 49999) ~/ 50000) * 50000;
  while (amounts.length < 6) {
    next += 50000;
    amounts.add(next);
  }
  return amounts.toList()..sort();
}

void _putCashAmount(TextEditingController controller, int amount) {
  final text = groupThousands('$amount');
  controller.value = TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
  );
}

class _CashSuggestions extends StatelessWidget {
  const _CashSuggestions({
    required this.total,
    required this.selected,
    required this.enabled,
    required this.onSelected,
  });

  final int total;
  final int? selected;
  final bool enabled;
  final ValueChanged<int>? onSelected;

  @override
  Widget build(BuildContext context) {
    final amounts = _cashSuggestions(total);
    if (amounts.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: GridView.count(
        crossAxisCount: 3,
        mainAxisSpacing: 5,
        crossAxisSpacing: 5,
        childAspectRatio: 2.45,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        children: [
          for (final amount in amounts)
            Center(
              child: ChoiceChip(
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 3),
                label: Text(
                  amount == total ? 'Pas ${rupiah(amount)}' : rupiah(amount),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10),
                ),
                selected: selected == amount,
                onSelected: !enabled || onSelected == null
                    ? null
                    : (_) => onSelected!(amount),
              ),
            ),
        ],
      ),
    );
  }
}

String _shiftFailureText(Failure failure) => failure.code == 'not_found'
    ? 'Server belum memuat fitur shift. Mulai ulang server lokal.'
    : failure.message;

class _CartLine {
  const _CartLine({
    required this.name,
    required this.price,
    required this.quantity,
    this.category,
  });
  final String name;
  final int price;
  final int quantity;
  final String? category;
  int get total => price * quantity;
  _CartLine copyWith({int? quantity}) => _CartLine(
    name: name,
    price: price,
    quantity: quantity ?? this.quantity,
    category: category,
  );
  Json toJson() => {
    'name': name,
    'price': price,
    'quantity': quantity,
    'category': category,
  };
  factory _CartLine.fromJson(Json json) => _CartLine(
    name: json['name'] as String,
    price: json['price'] as int,
    quantity: json['quantity'] as int,
    category: json['category'] as String?,
  );
}

class SalesPage extends StatefulWidget {
  const SalesPage(this.api, {super.key});
  final Api api;
  @override
  State<SalesPage> createState() => _SalesPageState();
}

class _SalesPageState extends State<SalesPage> {
  final secure = SecureLocalStore();
  final people = TextEditingController(text: '1');
  final openingCash = TextEditingController(text: '200.000');
  final cashReceived = TextEditingController();
  final transferReference = TextEditingController();
  late final storageKey =
      'wisata.sale.${widget.api.base}.${widget.api.session!.user}';
  late final cacheKey =
      'wisata.cache.${widget.api.base}.${widget.api.session!.user}';
  late final outboxKey =
      'wisata.outbox.${widget.api.base}.${widget.api.session!.user}';
  late final cartKey =
      'wisata.cart.${widget.api.base}.${widget.api.session!.user}';
  late final pausedKey =
      'wisata.paused.${widget.api.base}.${widget.api.session!.user}';
  List<_CartLine> cart = [];
  List<Json> paused = [];
  Future<void> cartSaveQueue = Future<void>.value();
  Json? shiftInfo;
  bool shiftLoading = true;
  bool shiftBusy = false;
  bool shiftEndpointMissing = false;
  Json? unresolved;
  Json? config;
  bool offlineMode = false;
  bool syncingOutbox = false;
  List<Json> pendingOrders = [];
  Timer? syncTimer;
  String selectedMethod = 'tunai';
  String? selectedTransferAccountId;
  bool loading = true;
  String? error;
  int? get quantity => int.tryParse(people.text);
  int? get parsedCash => parseNominal(cashReceived.text);
  List<String> get methodOptions =>
      (config?['methods'] as List?)?.cast<String>() ?? const [];
  List<String> get availableMethods {
    return methodOptions.where((method) {
      if (method == 'qris') {
        if (offlineMode && qrisAutoEnabled) return false;
        if (qrisAutoEnabled) return config?['qrisDynamicEnabled'] == true;
        return config?['qrisStaticConfigured'] == true;
      }
      if (method == 'transfer') return activeTransferAccounts.isNotEmpty;
      return method == 'tunai';
    }).toList();
  }

  String get effectiveMethod =>
      unresolved?['method'] as String? ??
      (availableMethods.contains(selectedMethod)
          ? selectedMethod
          : availableMethods.firstOrNull ?? selectedMethod);
  bool get qrisAutoEnabled => config?['qrisAutoEnabled'] == true;
  List<Json> get activeTransferAccounts =>
      ((config?['transferAccounts'] as List?) ?? [])
          .cast<Json>()
          .where((account) => account['active'] == true)
          .toList();
  bool get canSubmitCart =>
      unresolved != null ||
      (availableMethods.contains(effectiveMethod) &&
          switch (effectiveMethod) {
            'tunai' => (parsedCash ?? 0) >= cartTotal,
            'qris' =>
              (qrisAutoEnabled && config?['qrisDynamicEnabled'] == true) ||
                  (!qrisAutoEnabled && config?['qrisStaticConfigured'] == true),
            _ =>
              transferReference.text.trim().isNotEmpty &&
                  activeTransferAccounts.any(
                    (row) => row['id'] == selectedTransferAccountId,
                  ),
          });

  @override
  void initState() {
    super.initState();
    refresh();
    syncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!mounted) return;
      if (offlineMode && pendingOrders.isEmpty) {
        unawaited(refresh());
      } else {
        _syncOutbox();
      }
    });
  }

  Future<void> refresh() async {
    await readDraft();
    try {
      final responses = await Future.wait([
        widget.api.settings(),
        widget.api.currentShift(),
      ]);
      if (mounted) {
        setState(() {
          config = responses[0];
          offlineMode = widget.api.offlineMode;
          if (!availableMethods.contains(selectedMethod) &&
              availableMethods.isNotEmpty) {
            selectedMethod = availableMethods.first;
          }
          final accounts = ((responses[0]['transferAccounts'] as List?) ?? [])
              .cast<Json>()
              .where((row) => row['active'] == true)
              .toList();
          if (!accounts.any((row) => row['id'] == selectedTransferAccountId)) {
            selectedTransferAccountId = accounts.isEmpty
                ? null
                : accounts.first['id'] as String;
          }
          shiftInfo = responses[1];
          shiftLoading = false;
          error = null;
        });
      }
      await secure.write(
        cacheKey,
        jsonEncode({'config': responses[0], 'shiftInfo': responses[1]}),
      );
      await _readOutbox();
      await _syncOutbox();
    } on Failure catch (failure) {
      Json? cachedConfig;
      Json? cachedShift;
      try {
        final raw = await secure.read(cacheKey);
        if (raw != null) {
          final cached = jsonDecode(raw) as Json;
          cachedConfig = cached['config'] as Json?;
          cachedShift = cached['shiftInfo'] as Json?;
        }
      } catch (_) {}
      if (mounted) {
        setState(() {
          config = cachedConfig;
          shiftInfo = cachedShift;
          offlineMode = true;
          error = cachedConfig == null || cachedShift == null
              ? failure.message
              : null;
          shiftEndpointMissing = failure.code == 'not_found';
          shiftLoading = false;
        });
      }
      await _readOutbox();
    }
  }

  Future<void> _readOutbox() async {
    try {
      final raw = await secure.read(outboxKey);
      if (!mounted) return;
      setState(() {
        pendingOrders = raw == null
            ? <Json>[]
            : (jsonDecode(raw) as List).cast<Json>();
      });
    } catch (_) {
      if (mounted) {
        setState(() => error = 'Antrean transaksi tidak dapat dibaca.');
      }
    }
  }

  Future<void> _writeOutbox() async {
    await secure.write(outboxKey, jsonEncode(pendingOrders));
  }

  Json _withClientIdentity(Json source) {
    if (source['clientTickets'] is List && source['clientOrderNo'] is String) {
      return source;
    }
    final orderId = source['orderId'] as String;
    final suffix = orderId
        .substring(0, orderId.length < 12 ? orderId.length : 12)
        .toUpperCase();
    final lines = (source['lines'] as List).cast<Json>();
    return {
      ...source,
      'clientOrderNo': 'ORD-$suffix',
      'clientTickets': [
        for (var index = 0; index < lines.length; index++)
          {
            'number': 'TRX-$suffix-${index + 1}',
            if (lines[index]['category'] == null)
              'token': 'wisata:${requestId()}',
          },
      ],
    };
  }

  (Json, List<Ticket>) _offlineReceipt(Json request) {
    final now = DateTime.now().toUtc().toIso8601String();
    final method = request['method'] as String;
    final lines = (request['lines'] as List).cast<Json>();
    final identities = (request['clientTickets'] as List).cast<Json>();
    final total = lines.fold<int>(
      0,
      (sum, line) => sum + (line['quantity'] as int) * (line['quote'] as int),
    );
    final paid = method == 'tunai' || (method == 'qris' && !qrisAutoEnabled);
    final received = method == 'tunai' ? request['received'] as int : total;
    final shift = shiftInfo?['shift'] as Json?;
    final tickets = <Ticket>[];
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index];
      final identity = identities[index];
      final quantity = line['quantity'] as int;
      final unitPrice = line['quote'] as int;
      final lineTotal = quantity * unitPrice;
      final ticketPaid = paid ? now : null;
      final token = line['category'] == null && paid
          ? identity['token'] as String?
          : null;
      tickets.add(
        Ticket({
          'number': identity['number'],
          'quantity': quantity,
          'category': line['category'],
          'unitPrice': unitPrice,
          'total': lineTotal,
          'method': method,
          'reference': request['reference'],
          'cashier': widget.api.session?.user,
          'station': widget.api.session?.station,
          'shiftId': shift?['id'],
          'createdAt': now,
          'paidAt': ticketPaid,
          'paymentStatus': paid ? 'paid' : 'pending',
          'paymentHistory': [
            {
              'at': now,
              'by': widget.api.session?.user,
              'action': paid ? 'paid' : 'pending',
              'note': paid
                  ? 'Diterima di loket saat offline'
                  : 'Menunggu verifikasi Owner',
            },
          ],
          'token': token,
          'qrisAmount': method == 'qris' ? total : null,
          'received': method == 'tunai' && index == lines.length - 1
              ? received
              : (method == 'tunai' ? lineTotal : null),
          'change': method == 'tunai' && index == lines.length - 1
              ? received - total
              : 0,
          'siteName': config?['name'] ?? 'Wisata Pantai New Harton',
          'siteAddress': config?['address'] ?? '',
        }),
      );
    }
    return (
      {
        'orderId': request['orderId'],
        'orderNo': request['clientOrderNo'],
        'method': method,
        'receivedTotal': method == 'tunai' ? received : null,
        'change': method == 'tunai' ? received - total : null,
      },
      tickets,
    );
  }

  Future<void> _queueOfflineOrder(Json draft) async {
    final request = draft['request'] as Json;
    final method = request['method'] as String;
    final canPrint =
        method == 'tunai' || (method == 'qris' && !qrisAutoEnabled);
    if (canPrint) {
      final receipt = _offlineReceipt(request);
      final printKeys = <String, String>{
        for (final ticket in receipt.$2)
          if (ticket.paid) ticket.number: requestId(),
      };
      final withPrintState = {
        ...draft,
        'printedOffline': false,
        'printRequestKeys': printKeys,
      };
      final next = [...pendingOrders, withPrintState];
      pendingOrders = next;
      await _writeOutbox();
      var sent = false;
      try {
        sent = await _printNativeReceipt(receipt.$1, receipt.$2);
        if (!sent) {
          final document = await CartReceiptPage.createDocument(
            receipt.$1,
            receipt.$2,
          );
          sent = await _printWithInnerPrinter(document);
        }
      } catch (_) {
        sent = false;
      }
      if (sent) {
        final printed = {...withPrintState, 'printedOffline': true};
        pendingOrders = [
          for (final row in pendingOrders)
            if (row['orderId'] == draft['orderId']) printed else row,
        ];
        await _writeOutbox();
      }
    } else {
      pendingOrders = [...pendingOrders, draft];
      await _writeOutbox();
    }
  }

  Future<void> _syncOutbox() async {
    if (syncingOutbox ||
        pendingOrders.isEmpty ||
        widget.api.session?.offline == true) {
      return;
    }
    final wasOffline = offlineMode;
    syncingOutbox = true;
    try {
      final remaining = <Json>[];
      final queued = List<Json>.from(pendingOrders);
      var connectionLost = false;
      for (var index = 0; index < queued.length; index++) {
        final order = queued[index];
        var retryOrder = order;
        try {
          final synced = await widget.api.sellCart(order['request'] as Json);
          final keys = (order['printRequestKeys'] as Json?) ?? const {};
          final syncedTickets = (synced['tickets'] as List? ?? const [])
              .cast<Json>()
              .map(Ticket.new)
              .toList();
          if (keys.isNotEmpty && order['printedOffline'] != true) {
            if (syncedTickets.isEmpty ||
                syncedTickets.any((ticket) => !ticket.paid)) {
              throw const Failure('sync_pending', 'Transaksi belum lunas.');
            }
            var printed = false;
            try {
              printed = await _printNativeReceipt(synced, syncedTickets);
              if (!printed) {
                final document = await CartReceiptPage.createDocument(
                  synced,
                  syncedTickets,
                );
                printed = await _printWithInnerPrinter(document);
              }
            } catch (_) {
              printed = false;
            }
            if (!printed) {
              throw const Failure('printer_pending', 'Printer belum siap.');
            }
            retryOrder = {...order, 'printedOffline': true};
            pendingOrders = [
              for (final row in pendingOrders)
                if (row['orderId'] == order['orderId']) retryOrder else row,
            ];
            await _writeOutbox();
          }
          if (keys.isNotEmpty) {
            for (final ticket in syncedTickets) {
              if (!ticket.paid) continue;
              await widget.api.recordPrint(
                ticket.number,
                'sent',
                requestKey: keys[ticket.number] as String?,
              );
            }
          }
        } on Failure catch (failure) {
          remaining.add(retryOrder);
          if (failure.code == 'connection' || failure.code == 'server_error') {
            connectionLost = true;
            remaining.addAll(queued.skip(index + 1));
            break;
          }
        } catch (_) {
          connectionLost = true;
          remaining.add(retryOrder);
          remaining.addAll(queued.skip(index + 1));
          break;
        }
      }
      final queuedIds = queued.map((order) => order['orderId']).toSet();
      final addedDuringSync = pendingOrders
          .where((order) => !queuedIds.contains(order['orderId']))
          .toList();
      final stillOffline =
          connectionLost || (addedDuringSync.isNotEmpty && offlineMode);
      pendingOrders = [...remaining, ...addedDuringSync];
      await _writeOutbox();
      if (mounted) {
        setState(() {
          offlineMode = stillOffline;
        });
      }
      if (wasOffline && !stillOffline && mounted) {
        unawaited(refresh());
      }
    } finally {
      syncingOutbox = false;
    }
  }

  Future<void> readDraft() async {
    try {
      final values = await Future.wait([
        secure.read(storageKey),
        secure.read(cartKey),
        secure.read(pausedKey),
      ]);
      if (!mounted) return;
      final raw = values[0];
      final savedCart = values[1];
      final savedPaused = values[2];
      setState(() {
        loading = false;
        unresolved = raw == null ? null : (jsonDecode(raw) as Json);
        cart = savedCart == null
            ? []
            : (jsonDecode(savedCart) as List)
                  .cast<Json>()
                  .map(_CartLine.fromJson)
                  .toList();
        paused = savedPaused == null
            ? []
            : (jsonDecode(savedPaused) as List).cast<Json>();
        if (unresolved != null &&
            unresolved!['cartLines'] == null &&
            unresolved!['category'] == null) {
          people.text = '${unresolved!['quantity']}';
        }
        error = null;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          loading = false;
          error =
              'Draf di perangkat tidak dapat dibaca. Periksa Riwayat sebelum membuat transaksi baru.';
        });
      }
    }
  }

  @override
  void dispose() {
    syncTimer?.cancel();
    people.dispose();
    openingCash.dispose();
    cashReceived.dispose();
    transferReference.dispose();
    super.dispose();
  }

  Future<void> openShift() async {
    final amount = parseNominal(openingCash.text);
    if (shiftBusy || amount == null || amount < 0) return;
    setState(() => shiftBusy = true);
    try {
      final opened = await widget.api.openShift(amount, requestId());
      if (!mounted) return;
      setState(() {
        shiftInfo = {'shift': opened};
        openingCash.text = '200.000';
      });
      if (config != null) {
        await secure.write(
          cacheKey,
          jsonEncode({'config': config, 'shiftInfo': shiftInfo}),
        );
      }
    } on Failure catch (failure) {
      try {
        final current = await widget.api.currentShift();
        final opened = current['shift'] as Json?;
        if (opened?['cashier'] == widget.api.session?.user && mounted) {
          setState(() {
            shiftInfo = current;
            error = null;
          });
          return;
        }
      } on Failure {
        // Keep the original error when the follow-up status check also fails.
      }
      if (mounted) {
        setState(() {
          error = _shiftFailureText(failure);
          shiftEndpointMissing = failure.code == 'not_found';
        });
      }
    } finally {
      if (mounted) setState(() => shiftBusy = false);
    }
  }

  Future<void> checkout({Json? parking, int? vehicleCount}) async {
    if (loading ||
        (unresolved == null && vehicleCount == null && (quantity ?? 0) < 1)) {
      return;
    }
    final ticket = await Navigator.of(context).push<Ticket>(
      MaterialPageRoute(
        builder: (context) => CheckoutPage(
          api: widget.api,
          count:
              (unresolved?['quantity'] as int?) ??
              vehicleCount ??
              quantity ??
              1,
          secure: secure,
          price:
              (unresolved?['quote'] as int?) ??
              (parking?['price'] as int?) ??
              (config?['admissionRate'] as int),
          category:
              (unresolved?['category'] as String?) ??
              (parking?['name'] as String?),
          methods: (config?['methods'] as List?)?.cast<String>() ?? ['tunai'],
          storageKey: storageKey,
          unresolved: unresolved,
        ),
      ),
    );
    if (!mounted) return;
    if (ticket == null) return;
    if (ticket.category == null) people.text = '1';
    if (ticket.paid) {
      try {
        final sent = await _printNativeReceipt(const {}, [ticket]);
        if (sent) {
          unawaited(
            widget.api
                .recordPrint(ticket.number, 'sent')
                .then<void>((_) {}, onError: (Object _) {}),
          );
          if (mounted) setState(() {});
          return;
        }
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Pembayaran tersimpan. Struk bisa dicetak dari riwayat.',
              ),
            ),
          );
        }
        return;
      }
    }
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (context) => ReceiptPage(widget.api, ticket)),
    );
    if (mounted) setState(() {});
  }

  Future<void> selectParking(List<Json> categories) async {
    final result = await showDialog<(Json, int)>(
      context: context,
      builder: (context) => ParkingDialog(categories),
    );
    if (result != null && mounted) {
      await checkout(parking: result.$1, vehicleCount: result.$2);
    }
  }

  int get cartTotal => cart.fold<int>(0, (sum, line) => sum + line.total);

  Future<void> _saveCartState() {
    final activeSnapshot = jsonEncode([for (final line in cart) line.toJson()]);
    final pausedSnapshot = jsonEncode(paused);
    cartSaveQueue = cartSaveQueue
        .then((_) async {
          await secure.write(pausedKey, pausedSnapshot);
          await secure.write(cartKey, activeSnapshot);
        })
        .catchError((_) {
          if (mounted) {
            setState(
              () => error = 'Keranjang tidak bisa disimpan di perangkat.',
            );
          }
        });
    return cartSaveQueue;
  }

  Future<void> addProduct(String? category, String name, int price) async {
    if (unresolved != null) return;
    setState(() {
      final index = cart.indexWhere((line) => line.category == category);
      if (index < 0) {
        if (cart.length >= 20) return;
        cart = [
          ...cart,
          _CartLine(name: name, category: category, price: price, quantity: 1),
        ];
      } else if (cart[index].quantity < 100000) {
        cart = [
          for (var i = 0; i < cart.length; i++)
            if (i == index)
              cart[i].copyWith(quantity: cart[i].quantity + 1)
            else
              cart[i],
        ];
      }
    });
    await _saveCartState();
  }

  Future<void> changeCartLine(int index, int delta) async {
    final next = cart[index].quantity + delta;
    setState(() {
      if (next <= 0) {
        cart = [...cart]..removeAt(index);
      } else {
        cart = [
          for (var i = 0; i < cart.length; i++)
            if (i == index) cart[i].copyWith(quantity: next) else cart[i],
        ];
      }
    });
    await _saveCartState();
  }

  Future<void> showCartDetails() async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          top: false,
          child: SizedBox(
            height: MediaQuery.sizeOf(context).height * .68,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 4, 18, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Isi keranjang',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    child: cart.isEmpty
                        ? const Center(
                            child: Text(
                              'Keranjang kosong',
                              style: TextStyle(color: muted),
                            ),
                          )
                        : ListView.separated(
                            itemCount: cart.length,
                            separatorBuilder: (_, _) =>
                                const Divider(height: 1),
                            itemBuilder: (context, index) {
                              final line = cart[index];
                              return Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 9,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            line.name,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                          Text(
                                            '${rupiah(line.price)} × ${line.quantity}',
                                            style: const TextStyle(
                                              color: muted,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    IconButton(
                                      tooltip: 'Kurangi',
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () async {
                                        await changeCartLine(index, -1);
                                        setSheetState(() {});
                                      },
                                      icon: const Icon(
                                        Icons.remove_circle_outline_rounded,
                                      ),
                                    ),
                                    Text(
                                      '${line.quantity}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    IconButton(
                                      tooltip: 'Tambah',
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () async {
                                        await changeCartLine(index, 1);
                                        setSheetState(() {});
                                      },
                                      icon: const Icon(
                                        Icons.add_circle_outline_rounded,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                  ),
                  const Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Row(
                      children: [
                        const Expanded(
                          child: Text(
                            'Total',
                            style: TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                        Text(
                          rupiah(cartTotal),
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> pauseCart() async {
    if (cart.isEmpty || unresolved != null) return;
    final now = DateTime.now().toUtc().toIso8601String();
    setState(() {
      paused = [
        ...paused,
        {
          'id': requestId(),
          'label': 'Tunda ${timeWib(now)}',
          'createdAt': now,
          'lines': [for (final line in cart) line.toJson()],
        },
      ];
      cart = [];
      cashReceived.clear();
      transferReference.clear();
    });
    await _saveCartState();
  }

  Future<void> resumeCart() async {
    if (paused.isEmpty || unresolved != null) return;
    final index = await showDialog<int>(
      context: context,
      builder: (_) => _PausedCartDialog(paused),
    );
    if (index == null || !mounted) return;
    final selected = paused[index];
    final archived = [
      if (cart.isNotEmpty)
        {
          'id': requestId(),
          'label': 'Tunda ${timeWib(DateTime.now().toUtc().toIso8601String())}',
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'lines': [for (final line in cart) line.toJson()],
        },
      for (var i = 0; i < paused.length; i++)
        if (i != index) paused[i],
    ];
    setState(() {
      paused = archived;
      cart = (selected['lines'] as List)
          .cast<Json>()
          .map(_CartLine.fromJson)
          .toList();
      cashReceived.clear();
      transferReference.clear();
    });
    await _saveCartState();
  }

  Future<void> checkoutCart() async {
    if (unresolved != null && unresolved!['cartLines'] == null) {
      await checkout();
      return;
    }
    if (unresolved == null && cart.isEmpty) return;
    setState(() {
      loading = true;
      error = null;
    });
    Json? result;
    final List<Json> lines =
        (unresolved?['cartLines'] as List?)?.cast<Json>() ??
        [for (final line in cart) line.toJson()];
    final orderId = unresolved?['orderId'] as String? ?? requestId();
    final method = unresolved?['method'] as String? ?? selectedMethod;
    Map<String, dynamic>? draft;
    var queuedOffline = false;
    try {
      if (offlineMode && method == 'qris' && qrisAutoEnabled) {
        throw const Failure(
          'qris_dynamic_offline',
          'QRIS dinamis perlu koneksi server. Pilih tunai, transfer, atau QRIS statis.',
        );
      }
      if (unresolved == null && method == 'qris' && !qrisAutoEnabled) {
        final payload = config?['qrisStaticPayload'] as String?;
        if (payload == null || payload.isEmpty) {
          throw const Failure(
            'qris_static_missing',
            'QRIS statis belum dipasang di server.',
          );
        }
        final accepted = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('QRIS statis'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('Tagihan ${rupiah(cartTotal)}'),
                const SizedBox(height: 8),
                QrImageView(data: payload, size: 210),
                const SizedBox(height: 6),
                const Text(
                  'Pastikan dana sudah masuk, lalu ambil foto bukti pembayaran.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: muted),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Batal'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Dana diterima'),
              ),
            ],
          ),
        );
        if (accepted != true) return;
      }
      String? proofImage = unresolved?['request'] is Json
          ? (unresolved!['request'] as Json)['proofImage'] as String?
          : null;
      final needsPhoto =
          method == 'transfer' || (method == 'qris' && !qrisAutoEnabled);
      if (unresolved == null && needsPhoto) {
        final photo = await ImagePicker().pickImage(
          source: ImageSource.camera,
          imageQuality: 72,
          maxWidth: 1280,
          maxHeight: 1280,
        );
        if (photo == null) return;
        final bytes = await photo.readAsBytes();
        if (bytes.length > 1000000) {
          throw const Failure(
            'payment_proof_large',
            'Foto terlalu besar. Ambil ulang dengan jarak lebih dekat.',
          );
        }
        proofImage = base64Encode(bytes);
      }
      final Json request = _withClientIdentity(
        unresolved?['request'] as Json? ??
            {
              'orderId': orderId,
              'method': method,
              'lines': [
                for (final line in lines)
                  {
                    'category': line['category'],
                    'quantity': line['quantity'],
                    'quote': line['price'],
                  },
              ],
              if (method == 'tunai') 'received': parsedCash,
              if (method == 'transfer') ...{
                'reference': transferReference.text.trim(),
                'transferAccountId': selectedTransferAccountId,
              },
              if (proofImage != null) 'proofImage': proofImage,
            },
      );
      draft = <String, dynamic>{
        'orderId': orderId,
        'method': method,
        'cartLines': lines,
        'received': method == 'tunai' ? parsedCash : null,
        'reference': method == 'transfer'
            ? transferReference.text.trim()
            : null,
        'request': request,
      };
      if (unresolved == null) {
        await secure.write(storageKey, jsonEncode(draft));
      }
      if (offlineMode) {
        await _queueOfflineOrder(draft);
        queuedOffline = true;
      } else {
        result = await widget.api.sellCart(request);
      }
      await secure.delete(storageKey);
    } on Failure catch (failure) {
      if ((failure.code == 'connection' ||
              failure.code == 'server_error' ||
              failure.code == 'offline_read_only') &&
          draft != null) {
        try {
          if (!pendingOrders.any(
            (row) => row['orderId'] == draft!['orderId'],
          )) {
            await _queueOfflineOrder(draft);
          }
          await secure.delete(storageKey);
          queuedOffline = true;
          if (mounted) {
            setState(() {
              offlineMode = true;
              error = null;
            });
          }
        } catch (_) {
          if (mounted) {
            setState(() {
              unresolved = draft;
              error =
                  'Transaksi belum tersimpan. Jangan ulangi pembayaran; coba lagi.';
            });
          }
        }
      } else {
        final uncertain =
            failure.uncertain ||
            failure.code == 'session_required' ||
            failure.code == 'request_conflict';
        if (uncertain && draft != null) {
          await secure.write(storageKey, jsonEncode(draft));
          if (mounted) setState(() => unresolved = draft);
        } else {
          if (draft != null) await secure.delete(storageKey);
          if (mounted) setState(() => error = failure.message);
        }
      }
    } catch (_) {
      if (mounted) {
        if (draft != null) {
          await secure.write(storageKey, jsonEncode(draft));
          setState(() {
            unresolved = draft;
            error =
                'Order belum dipastikan. Cek order yang sama sebelum menerima pembayaran lagi.';
          });
        } else {
          setState(() => error = 'Kamera bukti tidak dapat dibuka. Coba lagi.');
        }
      }
    } finally {
      if (mounted) setState(() => loading = false);
    }
    final completedOrder = result;
    if (queuedOffline) {
      if (!mounted) return;
      setState(() {
        cart = [];
        cashReceived.clear();
        transferReference.clear();
      });
      await _saveCartState();
      if (!mounted) return;
      return;
    }
    if (!mounted || completedOrder == null) return;
    setState(() {
      cart = [];
      unresolved = null;
      cashReceived.clear();
      transferReference.clear();
    });
    await _saveCartState();
    if (!mounted) return;
    if (completedOrder['method'] == 'transfer') {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Bukti transfer dikirim ke Owner.')),
      );
      return;
    }
    final completedTickets =
        (completedOrder['tickets'] as List?)
            ?.cast<Json>()
            .map(Ticket.new)
            .toList() ??
        const <Ticket>[];
    if (completedTickets.isNotEmpty &&
        completedTickets.every((ticket) => ticket.paid)) {
      try {
        final sent = await _printNativeReceipt(
          completedOrder,
          completedTickets,
        );
        if (sent) {
          for (final ticket in completedTickets) {
            unawaited(
              widget.api
                  .recordPrint(ticket.number, 'sent')
                  .then<void>((_) {}, onError: (Object _) {}),
            );
          }
          if (mounted) setState(() {});
          return;
        }
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Pembayaran tersimpan. Cek printer atau cetak dari riwayat.',
              ),
            ),
          );
        }
        return;
      }
    }
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => CartReceiptPage(widget.api, completedOrder),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final shift = shiftInfo?['shift'] as Json?;
    final ownedShift =
        shift != null &&
        shift['cashier'] == widget.api.session?.user &&
        shift['status'] == 'open';
    if (shiftLoading) {
      return const PageBody(
        title: 'Loket',
        subtitle: 'Memeriksa shift',
        showHeader: false,
        children: [LinearProgressIndicator()],
      );
    }
    if (!ownedShift) {
      final otherShift = shift != null && shift['status'] == 'open';
      return PageBody(
        title: otherShift ? 'Shift berlangsung' : 'Buka shift',
        subtitle: widget.api.session?.station ?? 'Loket',
        showHeader: false,
        children: [
          if (error != null)
            Notice(
              shiftEndpointMissing ? 'Server perlu dimulai ulang' : 'Shift',
              shiftEndpointMissing
                  ? 'Mulai ulang server lokal, lalu muat ulang aplikasi.'
                  : error!,
              kind: shiftEndpointMissing ? 'warning' : 'error',
            ),
          if (otherShift)
            Notice(
              'Loket sedang digunakan',
              'Shift ${shift['cashier']} masih terbuka. Hubungi petugas tersebut atau Owner.',
              kind: 'warning',
            )
          else ...[
            const Notice(
              'Hitung kas awal',
              'Masukkan uang tunai yang ada di laci sebelum transaksi dimulai.',
            ),
            TextField(
              controller: openingCash,
              keyboardType: TextInputType.number,
              inputFormatters: const [ThousandsSeparatorInputFormatter()],
              decoration: const InputDecoration(
                labelText: 'Kas di laci',
                prefixText: 'Rp ',
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            ActionButton(
              shiftBusy ? 'Membuka shift…' : 'Buka shift',
              shiftBusy || parseNominal(openingCash.text) == null
                  ? null
                  : openShift,
            ),
          ],
          if (error != null)
            ActionButton('Coba lagi', refresh, secondary: true),
        ],
      );
    }
    final price = config?['admissionRate'] as int?;
    final products =
        <({String name, String? category, int price, IconData icon})>[
          if (price != null)
            (
              name: 'Tiket masuk',
              category: null,
              price: price,
              icon: Icons.confirmation_number_outlined,
            ),
        ];
    final productWidth = ((MediaQuery.sizeOf(context).width - 54) / 2).clamp(
      128.0,
      230.0,
    );
    return PageBody(
      title: 'Transaksi',
      subtitle: widget.api.session?.station ?? 'Loket',
      showHeader: false,
      footerEdgeToEdge: true,
      footer: Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          border: const Border(
            top: BorderSide(color: border),
            left: BorderSide(color: border),
            right: BorderSide(color: border),
          ),
          boxShadow: [
            BoxShadow(
              color: ink.withValues(alpha: .06),
              blurRadius: 14,
              offset: const Offset(0, -4),
            ),
          ],
        ),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (cart.isNotEmpty || unresolved != null) ...[
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: cart.isNotEmpty ? showCartDetails : null,
                      borderRadius: BorderRadius.circular(10),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 5),
                        child: Row(
                          children: [
                            const Text(
                              'Keranjang',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '${cart.fold<int>(0, (sum, line) => sum + line.quantity)} tiket · ${cart.length} jenis',
                              style: const TextStyle(
                                color: muted,
                                fontSize: 12,
                              ),
                            ),
                            if (cart.isNotEmpty)
                              const Padding(
                                padding: EdgeInsets.only(left: 2),
                                child: Icon(
                                  Icons.expand_more_rounded,
                                  size: 18,
                                  color: muted,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (cart.isNotEmpty && unresolved == null)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: 'Jeda keranjang',
                      onPressed: pauseCart,
                      icon: const Icon(
                        Icons.pause_circle_outline_rounded,
                        size: 21,
                      ),
                    ),
                  Text(
                    rupiah(cartTotal),
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Divider(height: 1),
              ),
              if (methodOptions.isNotEmpty)
                Wrap(
                  spacing: 8,
                  runSpacing: 0,
                  children: [
                    for (final (key, label) in [
                      ('tunai', 'Tunai'),
                      ('qris', 'QRIS'),
                      ('transfer', 'Transfer'),
                    ])
                      if (methodOptions.contains(key))
                        ChoiceChip(
                          visualDensity: VisualDensity.compact,
                          label: Text(label),
                          selected: effectiveMethod == key,
                          onSelected:
                              unresolved != null ||
                                  !availableMethods.contains(key)
                              ? null
                              : (_) => setState(() {
                                  selectedMethod = key;
                                  error = null;
                                }),
                        ),
                  ],
                ),
              const SizedBox(height: 8),
              if (availableMethods.isNotEmpty &&
                  effectiveMethod == 'tunai') ...[
                TextField(
                  controller: cashReceived,
                  keyboardType: TextInputType.number,
                  inputFormatters: const [
                    ThousandsSeparatorInputFormatter(maxDigits: 11),
                  ],
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: 'Uang diterima',
                    prefixText: 'Rp ',
                    errorText: parsedCash != null && parsedCash! < cartTotal
                        ? 'Kurang ${rupiah(cartTotal - parsedCash!)}'
                        : null,
                  ),
                  onChanged: (_) => setState(() => error = null),
                ),
                _CashSuggestions(
                  total: cartTotal,
                  selected: parsedCash,
                  enabled: !loading && unresolved == null,
                  onSelected: unresolved != null
                      ? null
                      : (amount) => setState(() {
                          _putCashAmount(cashReceived, amount);
                          error = null;
                        }),
                ),
                if (parsedCash != null && parsedCash! >= cartTotal)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: Text(
                        'Kembalian ${rupiah(parsedCash! - cartTotal)}',
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ),
                  ),
              ] else if (availableMethods.isNotEmpty &&
                  effectiveMethod == 'transfer') ...[
                DropdownButtonFormField<String>(
                  initialValue:
                      activeTransferAccounts.any(
                        (row) => row['id'] == selectedTransferAccountId,
                      )
                      ? selectedTransferAccountId
                      : null,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: 'Rekening tujuan',
                  ),
                  items: [
                    for (final account in activeTransferAccounts)
                      DropdownMenuItem<String>(
                        value: account['id'] as String,
                        child: Text(
                          '${account['bank']} · ${account['number']} · ${account['name']}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: unresolved != null
                      ? null
                      : (value) => setState(() {
                          selectedTransferAccountId = value;
                          error = null;
                        }),
                ),
                for (final account in activeTransferAccounts)
                  if (account['id'] == selectedTransferAccountId)
                    Padding(
                      padding: const EdgeInsets.only(top: 4, left: 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'Atas nama ${account['name']}',
                          style: const TextStyle(color: muted, fontSize: 12),
                        ),
                      ),
                    ),
                TextField(
                  controller: transferReference,
                  maxLength: 100,
                  decoration: const InputDecoration(
                    isDense: true,
                    labelText: 'Referensi transfer',
                    counterText: '',
                  ),
                  onChanged: (_) => setState(() => error = null),
                ),
              ],
            ],
            const SizedBox(height: 8),
            ActionButton(
              unresolved != null
                  ? 'Cek order yang sama'
                  : cart.isEmpty
                  ? 'Pilih tiket'
                  : effectiveMethod == 'transfer'
                  ? 'Kirim bukti transfer'
                  : effectiveMethod == 'qris'
                  ? 'Lanjut QRIS'
                  : 'Bayar tunai',
              loading ||
                      (error != null && unresolved == null) ||
                      (config == null && unresolved == null) ||
                      (unresolved == null && (cart.isEmpty || !canSubmitCart))
                  ? null
                  : checkoutCart,
            ),
          ],
        ),
      ),
      children: [
        if (error != null)
          Notice(
            shiftEndpointMissing ? 'Server perlu dimulai ulang' : 'Shift',
            shiftEndpointMissing
                ? 'Mulai ulang server lokal, lalu muat ulang aplikasi.'
                : error!,
            kind: shiftEndpointMissing ? 'warning' : 'error',
          ),
        if (loading) const LinearProgressIndicator(),
        if (error != null)
          ActionButton('Coba ulang koneksi', refresh, secondary: true),
        if (unresolved != null)
          const Notice(
            'Pembayaran belum dipastikan',
            'Lanjutkan order yang sama sebelum transaksi baru.',
            kind: 'warning',
          ),
        const Text(
          'Pilih jenis tiket',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            for (final product in products)
              SizedBox(
                width: productWidth,
                child: _productCard(
                  product.name,
                  product.category,
                  product.price,
                  product.icon,
                  unresolved == null && !loading && error == null,
                ),
              ),
          ],
        ),
        if (paused.isNotEmpty)
          OutlinedButton.icon(
            onPressed: unresolved == null ? resumeCart : null,
            icon: const Icon(Icons.history_rounded),
            label: Text('Transaksi dijeda · ${paused.length}'),
          ),
      ],
    );
  }

  Widget _productCard(
    String name,
    String? category,
    int price,
    IconData icon,
    bool enabled,
  ) {
    final matching = cart.where((line) => line.category == category).toList();
    final quantity = matching.isEmpty ? null : matching.first.quantity;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: enabled ? () => addProduct(category, name, price) : null,
        borderRadius: BorderRadius.circular(16),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          height: 116,
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            color: quantity == null ? Colors.white : const Color(0xfff0f8ff),
            border: Border.all(
              color: quantity == null ? border : emerald,
              width: quantity == null ? 1 : 1.4,
            ),
            boxShadow: quantity == null
                ? null
                : [
                    BoxShadow(
                      color: emerald.withValues(alpha: .08),
                      blurRadius: 10,
                      offset: const Offset(0, 3),
                    ),
                  ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: quantity == null ? mint : emerald,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      icon,
                      color: quantity == null ? forest : Colors.white,
                      size: 20,
                    ),
                  ),
                  const Spacer(),
                  if (quantity != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: mint,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        '×$quantity',
                        style: const TextStyle(
                          color: forest,
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    )
                  else
                    const Icon(
                      Icons.add_circle_outline_rounded,
                      color: emerald,
                      size: 21,
                    ),
                ],
              ),
              const Spacer(),
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: ink,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                rupiah(price),
                style: const TextStyle(
                  color: forest,
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PausedCartDialog extends StatelessWidget {
  const _PausedCartDialog(this.paused);
  final List<Json> paused;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Transaksi dijeda'),
    content: SizedBox(
      width: 420,
      height: (MediaQuery.sizeOf(context).height * .45).clamp(150, 420),
      child: ListView.separated(
        itemCount: paused.length,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (context, index) {
          final entry = paused[index];
          final lines = (entry['lines'] as List).cast<Json>();
          final total = lines.fold<int>(
            0,
            (sum, line) =>
                sum + (line['price'] as int) * (line['quantity'] as int),
          );
          return ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(entry['label'] as String),
            subtitle: Text('${lines.length} jenis · ${rupiah(total)}'),
            trailing: const Icon(Icons.play_arrow_rounded),
            onTap: () => Navigator.pop(context, index),
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Tutup'),
      ),
    ],
  );
}

class ParkingDialog extends StatefulWidget {
  const ParkingDialog(this.categories, {super.key});
  final List<Json> categories;
  @override
  State<ParkingDialog> createState() => _ParkingDialogState();
}

class _ParkingDialogState extends State<ParkingDialog> {
  late Json category = widget.categories.first;
  final quantity = TextEditingController(text: '1');
  @override
  void dispose() {
    quantity.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final count = int.tryParse(quantity.text) ?? 0;
    final price = category['price'] as int;
    return AlertDialog(
      title: const Text('Tagihan parkir'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<Json>(
            initialValue: category,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Kategori kendaraan'),
            items: [
              for (final row in widget.categories)
                DropdownMenuItem(
                  value: row,
                  child: Text(row['name'] as String),
                ),
            ],
            onChanged: (value) => setState(() => category = value ?? category),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: quantity,
            decoration: const InputDecoration(labelText: 'Jumlah kendaraan'),
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(5),
            ],
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          Text(
            'Total parkir ${rupiah(count * price)}',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        FilledButton(
          onPressed: count < 1
              ? null
              : () => Navigator.pop(context, (category, count)),
          child: const Text('Lanjut'),
        ),
      ],
    );
  }
}

class ShiftCloseDialog extends StatefulWidget {
  const ShiftCloseDialog({super.key});

  @override
  State<ShiftCloseDialog> createState() => _ShiftCloseDialogState();
}

class _ShiftCloseDialogState extends State<ShiftCloseDialog> {
  final cash = TextEditingController();

  @override
  void dispose() {
    cash.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final amount = parseNominal(cash.text);
    return AlertDialog(
      title: const Text('Tutup shift'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('Hitung uang di laci, lalu masukkan jumlahnya.'),
            const SizedBox(height: 10),
            TextField(
              controller: cash,
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: const [ThousandsSeparatorInputFormatter()],
              decoration: const InputDecoration(
                labelText: 'Uang di laci',
                prefixText: 'Rp ',
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        FilledButton(
          onPressed: amount == null
              ? null
              : () => Navigator.pop(context, amount),
          child: const Text('Tutup shift'),
        ),
      ],
    );
  }
}

class CartCheckoutPage extends StatefulWidget {
  const CartCheckoutPage({
    super.key,
    required this.api,
    required this.secure,
    required this.storageKey,
    required this.lines,
    required this.method,
    required this.qrisEnabled,
    this.unresolved,
  });
  final Api api;
  final SecureLocalStore secure;
  final String storageKey;
  final List<Json> lines;
  final String method;
  final bool qrisEnabled;
  final Json? unresolved;

  @override
  State<CartCheckoutPage> createState() => _CartCheckoutPageState();
}

class _CartCheckoutPageState extends State<CartCheckoutPage> {
  final received = TextEditingController();
  final reference = TextEditingController();
  late final List<Json> cartLines;
  late final String orderId;
  late String method;
  late Json? frozen;
  bool busy = false;
  late bool needsCheck;
  String? message;
  bool rejected = false;

  int get total => cartLines.fold<int>(
    0,
    (sum, line) => sum + (line['price'] as int) * (line['quantity'] as int),
  );
  int? get cash => parseNominal(received.text);
  bool get canPay => switch (method) {
    'tunai' => (cash ?? 0) >= total,
    'qris' => widget.qrisEnabled,
    _ => reference.text.trim().isNotEmpty,
  };

  @override
  void initState() {
    super.initState();
    cartLines =
        (widget.unresolved?['cartLines'] as List?)?.cast<Json>() ??
        widget.lines;
    orderId = widget.unresolved?['orderId'] as String? ?? requestId();
    method = widget.unresolved?['method'] as String? ?? widget.method;
    frozen = widget.unresolved?['request'] as Json?;
    needsCheck = widget.unresolved != null;
    received.text = groupThousands('${widget.unresolved?['received'] ?? ''}');
    reference.text = widget.unresolved?['reference'] as String? ?? '';
  }

  @override
  void dispose() {
    received.dispose();
    reference.dispose();
    super.dispose();
  }

  Json _request() => {
    'orderId': orderId,
    'method': method,
    'lines': [
      for (final line in cartLines)
        {
          'category': line['category'],
          'quantity': line['quantity'],
          'quote': line['price'],
        },
    ],
    if (method == 'tunai') 'received': cash,
    if (method == 'transfer') 'reference': reference.text.trim(),
  };

  Future<void> submit() async {
    if (busy || (!needsCheck && frozen == null && !canPay)) return;
    setState(() {
      busy = true;
      message = null;
      rejected = false;
    });
    final request = frozen ?? _request();
    final draft = <String, dynamic>{
      'orderId': orderId,
      'method': method,
      'cartLines': cartLines,
      'received': method == 'tunai' ? cash : null,
      'reference': method == 'transfer' ? reference.text.trim() : null,
      'request': request,
    };
    try {
      if (frozen == null) {
        await widget.secure.write(widget.storageKey, jsonEncode(draft));
        frozen = request;
      }
      final result = await widget.api.sellCart(request);
      await widget.secure.delete(widget.storageKey);
      if (mounted) Navigator.pop(context, result);
    } on Failure catch (failure) {
      final uncertain =
          failure.uncertain ||
          failure.code == 'session_required' ||
          failure.code == 'request_conflict';
      if (!uncertain) {
        try {
          await widget.secure.delete(widget.storageKey);
          frozen = null;
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          needsCheck = uncertain;
          rejected = !uncertain;
          message = failure.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          needsCheck = frozen != null;
          rejected = true;
          message =
              'Order belum terkonfirmasi. Cek order yang sama sebelum menerima pembayaran lagi.';
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Scaffold(
      body: PageBody(
        title: 'Pembayaran',
        subtitle:
            '${widget.api.session?.station ?? 'Loket'} · ${cartLines.length} jenis',
        onBack: busy ? null : () => Navigator.pop(context),
        footer: ActionButton(
          busy
              ? 'Menyimpan order…'
              : needsCheck
              ? 'Cek order yang sama'
              : method == 'tunai'
              ? 'Bayar ${rupiah(total)}'
              : method == 'qris'
              ? 'Tampilkan QRIS · ${rupiah(total)}'
              : 'Simpan transfer',
          busy || (!needsCheck && frozen == null && !canPay) ? null : submit,
        ),
        children: [
          Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final line in cartLines)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${line['name']} × ${line['quantity']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text(
                          rupiah(
                            (line['price'] as int) * (line['quantity'] as int),
                          ),
                        ),
                      ],
                    ),
                  ),
                const Divider(height: 18),
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Total',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    Text(
                      rupiah(total),
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (method != 'tunai')
            Amount(
              'Metode',
              method == 'qris' ? 'QRIS' : 'Transfer',
              'Dipilih dari keranjang',
            ),
          if (method == 'tunai') ...[
            TextField(
              controller: received,
              enabled: !busy && frozen == null,
              keyboardType: TextInputType.number,
              inputFormatters: const [
                ThousandsSeparatorInputFormatter(maxDigits: 11),
              ],
              decoration: InputDecoration(
                labelText: 'Tunai diterima',
                prefixText: 'Rp ',
                errorText: cash != null && cash! < total
                    ? 'Kurang ${rupiah(total - cash!)}'
                    : null,
              ),
              onChanged: (_) => setState(() {}),
            ),
            _CashSuggestions(
              total: total,
              selected: cash,
              enabled: !busy && frozen == null,
              onSelected: frozen != null
                  ? null
                  : (amount) => setState(() {
                      _putCashAmount(received, amount);
                      message = null;
                    }),
            ),
            if ((cash ?? 0) >= total)
              Notice('Kembalian', rupiah(cash! - total)),
          ] else if (method == 'transfer')
            TextField(
              controller: reference,
              enabled: !busy && frozen == null,
              maxLength: 100,
              decoration: const InputDecoration(
                labelText: 'Referensi pembayaran',
              ),
              onChanged: (_) => setState(() {}),
            ),
          if (method == 'qris' && !widget.qrisEnabled)
            const Notice(
              'QRIS belum aktif',
              'Owner perlu menghubungkan QRIS statis dan Notiflow.',
              kind: 'warning',
            ),
          if (method == 'transfer')
            const Notice(
              'Menunggu verifikasi Owner',
              'Tiket aktif setelah dana dikonfirmasi.',
              kind: 'warning',
            ),
          if (needsCheck)
            const Notice(
              'Order belum dipastikan',
              'Cek order yang sama. Jangan meminta pembayaran ulang.',
              kind: 'warning',
            ),
          if (message != null)
            Notice(
              rejected ? 'Pembayaran ditolak' : 'Status order',
              message!,
              kind: rejected ? 'error' : 'warning',
            ),
          if (busy) const LinearProgressIndicator(),
        ],
      ),
    ),
  );
}

class CartReceiptPage extends StatefulWidget {
  const CartReceiptPage(this.api, this.order, {super.key});
  final Api api;
  final Json order;

  static Future<pw.Document> createDocument(
    Json order,
    List<Ticket> tickets,
  ) async {
    final total = tickets.fold<int>(0, (sum, ticket) => sum + ticket.total);
    final paid = tickets.every((ticket) => ticket.paid);
    final bodyHeight = tickets.fold<double>(
      0,
      (height, ticket) => height + (ticket.token == null ? 20 : 55),
    );
    final paper = PdfPageFormat(
      58 * PdfPageFormat.mm,
      (54 + bodyHeight) * PdfPageFormat.mm,
      marginAll: 3 * PdfPageFormat.mm,
    );
    final document = pw.Document();
    final first = tickets.first;
    final siteName = first.data['siteName'] as String? ?? 'Tiket Wisata';
    final siteAddress = first.data['siteAddress'] as String? ?? '';
    document.addPage(
      pw.Page(
        pageFormat: paper,
        build: (_) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.center,
          children: [
            pw.Text(
              siteName,
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold),
            ),
            if (siteAddress.isNotEmpty)
              pw.Text(
                siteAddress,
                textAlign: pw.TextAlign.center,
                style: const pw.TextStyle(fontSize: 8),
              ),
            pw.SizedBox(height: 6),
            pw.Text(
              'ORDER ${order['orderNo'] ?? order['orderId']}',
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold),
            ),
            pw.Text(
              timeWib(first.createdAt),
              textAlign: pw.TextAlign.center,
              style: const pw.TextStyle(fontSize: 8),
            ),
            pw.Divider(),
            for (final ticket in tickets) ...[
              pw.Text(
                '${ticket.category ?? 'Tiket masuk'} · ${ticket.quantity} ${ticket.unit}',
                textAlign: pw.TextAlign.center,
                style: pw.TextStyle(
                  fontSize: 9,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
              pw.Text(
                '${rupiah(ticket.unitPrice)} × ${ticket.quantity} = ${rupiah(ticket.total)}',
                textAlign: pw.TextAlign.center,
                style: const pw.TextStyle(fontSize: 8),
              ),
              pw.Text(
                ticket.number,
                textAlign: pw.TextAlign.center,
                style: const pw.TextStyle(fontSize: 7),
              ),
              if (ticket.token != null) ...[
                pw.Center(
                  child: pw.BarcodeWidget(
                    barcode: pw.Barcode.qrCode(),
                    data: ticket.token!,
                    width: 88,
                    height: 88,
                  ),
                ),
                pw.Center(
                  child: pw.Text(
                    'QR tiket · berlaku satu kali',
                    style: const pw.TextStyle(fontSize: 7),
                  ),
                ),
              ],
              pw.SizedBox(height: 5),
            ],
            pw.Divider(),
            pw.Text(
              'TOTAL ${rupiah(total)}',
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
            ),
            pw.Text(tickets.first.methodLabel, textAlign: pw.TextAlign.center),
            if (tickets.first.method == 'qris' &&
                tickets.first.data['qrisAmount'] is int)
              pw.Text(
                'Tagihan QRIS ${rupiah(tickets.first.data['qrisAmount'] as int)}',
                textAlign: pw.TextAlign.center,
              ),
            if (order['receivedTotal'] is int)
              pw.Text(
                'Tunai ${rupiah(order['receivedTotal'] as int)}',
                textAlign: pw.TextAlign.center,
              ),
            if (order['change'] is int && (order['change'] as int) > 0)
              pw.Text(
                'Kembalian ${rupiah(order['change'] as int)}',
                textAlign: pw.TextAlign.center,
              ),
            if (!paid)
              pw.Text(
                'MENUNGGU PEMBAYARAN QRIS',
                textAlign: pw.TextAlign.center,
              ),
          ],
        ),
      ),
    );
    return document;
  }

  @override
  State<CartReceiptPage> createState() => _CartReceiptPageState();
}

class _CartReceiptPageState extends State<CartReceiptPage> {
  late List<Ticket> tickets = (widget.order['tickets'] as List)
      .cast<Json>()
      .map(Ticket.new)
      .toList();
  bool working = false;
  bool autoPrintAttempted = false;
  bool checkingPayment = false;
  Timer? paymentPoll;
  String? message;

  bool get paid => tickets.every((ticket) => ticket.paid);
  int get total => tickets.fold<int>(0, (sum, ticket) => sum + ticket.total);
  PdfPageFormat get paper {
    final bodyHeight = tickets.fold<double>(
      0,
      (height, ticket) => height + (ticket.token == null ? 20 : 55),
    );
    return PdfPageFormat(
      58 * PdfPageFormat.mm,
      (54 + bodyHeight) * PdfPageFormat.mm,
      marginAll: 3 * PdfPageFormat.mm,
    );
  }

  @override
  void initState() {
    super.initState();
    if (paid) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted || autoPrintAttempted) return;
        autoPrintAttempted = true;
        await printOrder();
      });
    } else if (tickets.first.method == 'qris') {
      paymentPoll = Timer.periodic(
        const Duration(seconds: 1),
        (_) => checkPayment(),
      );
    }
  }

  @override
  void dispose() {
    paymentPoll?.cancel();
    super.dispose();
  }

  Future<void> checkPayment() async {
    if (!mounted || working || checkingPayment || paid) return;
    checkingPayment = true;
    try {
      final current = await widget.api.saleCartStatus(
        widget.order['orderId'] as String,
      );
      if (current == null || !mounted) return;
      final rows = (current['tickets'] as List)
          .cast<Json>()
          .map(Ticket.new)
          .toList();
      final newlyPaid = rows.isNotEmpty && rows.every((ticket) => ticket.paid);
      setState(() => tickets = rows);
      if (newlyPaid) {
        paymentPoll?.cancel();
        if (!autoPrintAttempted) {
          autoPrintAttempted = true;
          if (mounted) await printOrder();
        }
      }
    } on Failure {
      // A brief local network interruption should not close this payment screen.
    } finally {
      checkingPayment = false;
    }
  }

  Future<void> printOrder() async {
    if (working || !paid) return;
    setState(() {
      working = true;
      message = null;
    });
    try {
      String result;
      if (kIsWeb) {
        final document = await CartReceiptPage.createDocument(
          widget.order,
          tickets,
        );
        await FileSaver.instance.saveFile(
          name: '${widget.order['orderNo'] ?? widget.order['orderId']}',
          fileExtension: 'pdf',
          mimeType: MimeType.pdf,
          bytes: await document.save(),
        );
        result = 'downloaded';
      } else {
        final sentNatively = await _printNativeReceipt(widget.order, tickets);
        if (sentNatively) {
          result = 'sent';
        } else {
          final document = await CartReceiptPage.createDocument(
            widget.order,
            tickets,
          );
          final sentDirectly = await _printWithInnerPrinter(document);
          if (sentDirectly) {
            result = 'sent';
          } else {
            final sent = await Printing.layoutPdf(
              name: '${widget.order['orderNo'] ?? widget.order['orderId']}.pdf',
              format: paper,
              onLayout: (_) async => document.save(),
            );
            result = sent ? 'sent' : 'cancelled';
          }
        }
      }
      for (final ticket in tickets) {
        try {
          await widget.api.recordPrint(ticket.number, result);
        } on Failure {
          // A failed print log does not change payment state.
        }
      }
      if (result == 'sent' || result == 'downloaded') {
        if (mounted) Navigator.pop(context);
      } else if (mounted) {
        setState(() => message = 'Cetak dibatalkan. Order tetap tersimpan.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => message = 'Struk belum bisa dicetak. Coba lagi.');
      }
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final orderNo = widget.order['orderNo'] ?? widget.order['orderId'];
    return Scaffold(
      backgroundColor: canvas,
      body: PageBody(
        title: paid ? 'Transaksi selesai' : 'Menunggu pembayaran',
        subtitle:
            '${tickets.length} tiket · ${widget.api.session?.station ?? 'Loket'}',
        footer: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ActionButton(
              'Kembali ke transaksi',
              working ? null : () => Navigator.pop(context),
            ),
            if (paid) ...[
              const SizedBox(height: 4),
              TextButton(
                onPressed: working ? null : printOrder,
                child: Text(
                  working
                      ? 'Menyiapkan struk…'
                      : kIsWeb
                      ? (tickets.any((ticket) => ticket.printCount > 0)
                            ? 'Unduh ulang struk'
                            : 'Unduh struk')
                      : (tickets.any((ticket) => ticket.printCount > 0)
                            ? 'Cetak ulang struk'
                            : 'Cetak struk'),
                ),
              ),
            ],
          ],
        ),
        children: [
          if (paid)
            const Notice(
              'Pembayaran berhasil',
              'Struk sedang diproses.',
              kind: 'info',
            )
          else if (tickets.first.method == 'qris' &&
              tickets.first.data['qrisPayload'] is String)
            Panel(
              outline: true,
              child: Column(
                children: [
                  const Text(
                    'Pindai QR untuk membayar',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 12),
                  QrImageView(
                    data: tickets.first.data['qrisPayload'] as String,
                    size: 190,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    rupiah(tickets.first.data['qrisAmount'] as int? ?? total),
                    style: const TextStyle(
                      color: ink,
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Menunggu pembayaran…',
                    style: TextStyle(color: muted),
                  ),
                ],
              ),
            )
          else if (!paid)
            const Notice(
              'Belum lunas',
              'Menunggu pembayaran dikonfirmasi.',
              kind: 'warning',
            ),
          Panel(
            outline: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Total', style: TextStyle(color: muted)),
                const SizedBox(height: 4),
                Text(
                  rupiah(total),
                  style: const TextStyle(
                    color: ink,
                    fontSize: 26,
                    height: 1.2,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 10),
                metric('Metode', tickets.first.methodLabel),
                metric('Order', '$orderNo'),
                if (widget.order['receivedTotal'] is int)
                  metric(
                    'Tunai diterima',
                    rupiah(widget.order['receivedTotal'] as int),
                  ),
                if (widget.order['change'] is int &&
                    (widget.order['change'] as int) > 0)
                  metric('Kembalian', rupiah(widget.order['change'] as int)),
              ],
            ),
          ),
          for (final ticket in tickets)
            Panel(
              outline: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    ticket.category ?? 'Tiket masuk',
                    style: const TextStyle(
                      color: ink,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${ticket.quantity} ${ticket.unit} · ${rupiah(ticket.total)}',
                    style: const TextStyle(color: muted),
                  ),
                  if (ticket.token != null) ...[
                    const SizedBox(height: 12),
                    Center(child: QrImageView(data: ticket.token!, size: 136)),
                    const SizedBox(height: 4),
                    Center(
                      child: Text(
                        ticket.number,
                        style: const TextStyle(color: muted, fontSize: 12),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          if (message != null)
            Notice('Status cetak', message!, kind: 'warning'),
        ],
      ),
    );
  }
}

class CheckoutPage extends StatefulWidget {
  const CheckoutPage({
    super.key,
    required this.api,
    required this.count,
    required this.price,
    required this.methods,
    required this.secure,
    required this.storageKey,
    this.unresolved,
    this.category,
  });
  final Api api;
  final int count;
  final int price;
  final String? category;
  final List<String> methods;
  final SecureLocalStore secure;
  final String storageKey;
  final Json? unresolved;
  @override
  State<CheckoutPage> createState() => _CheckoutPageState();
}

class _CheckoutPageState extends State<CheckoutPage> {
  final received = TextEditingController();
  final reference = TextEditingController();
  late final String id =
      (widget.unresolved?['requestId'] as String?) ?? requestId();
  late String method =
      (widget.unresolved?['method'] as String?) ??
      (widget.methods.contains('tunai') ? 'tunai' : widget.methods.first);
  late Json? frozen = widget.unresolved;
  late bool needsCheck = widget.unresolved != null;
  bool busy = false;
  String? message;
  bool rejected = false;
  int get total => widget.count * widget.price;
  String get unit => widget.category == null ? 'orang' : 'kendaraan';
  int? get cash => parseNominal(received.text);
  bool get canPay => method == 'tunai'
      ? (cash ?? 0) >= total
      : reference.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    final draft = widget.unresolved;
    if (draft != null) {
      received.text = groupThousands('${draft['received'] ?? ''}');
      reference.text = (draft['reference'] as String?) ?? '';
    }
    if (draft == null && total == 0) received.text = '0';
  }

  @override
  void dispose() {
    received.dispose();
    reference.dispose();
    super.dispose();
  }

  Future<void> finish(Ticket ticket) async {
    // The response confirmed the sale. If local cleanup fails, the next check
    // still uses the same request ID and returns this ticket.
    try {
      await widget.secure.delete(widget.storageKey);
    } catch (_) {}
    if (mounted) Navigator.pop(context, ticket);
  }

  Future<void> checkStatus() async {
    if (busy) return;
    setState(() {
      busy = true;
      message = null;
      rejected = false;
    });
    try {
      final ticket = await widget.api.saleStatus(id);
      if (ticket != null) {
        await finish(ticket);
      } else if (mounted) {
        setState(() {
          needsCheck = false;
          message =
              'Server belum menemukan draf ini. Kirim ulang draf yang sama tanpa meminta pembayaran lagi.';
        });
      }
    } on Failure catch (failure) {
      if (mounted) setState(() => message = failure.message);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> pay() async {
    if (busy || needsCheck || (frozen == null && !canPay)) return;
    final details =
        frozen ??
        <String, dynamic>{
          'requestId': id,
          'quantity': widget.count,
          'method': method,
          'quote': widget.price,
          if (widget.category != null) 'category': widget.category,
          if (method == 'tunai') 'received': cash,
          if (method != 'tunai') 'reference': reference.text.trim(),
        };
    setState(() {
      busy = true;
      message = null;
      rejected = false;
    });
    try {
      await widget.secure.write(widget.storageKey, jsonEncode(details));
      frozen = details;
      final ticket = await widget.api.sell(details);
      await finish(ticket);
    } on Failure catch (failure) {
      final checkFirst =
          failure.uncertain ||
          failure.code == 'session_required' ||
          failure.code == 'request_conflict';
      if (!checkFirst) {
        try {
          await widget.secure.delete(widget.storageKey);
          frozen = null;
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          needsCheck = checkFirst;
          rejected = !checkFirst;
          message = failure.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          needsCheck = frozen != null;
          message =
              'Draf tidak dapat disimpan di perangkat. Periksa penyimpanan sebelum melanjutkan.';
          rejected = true;
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Scaffold(
      body: PageBody(
        title: widget.category == null ? 'Bayar tiket masuk' : 'Bayar parkir',
        subtitle: widget.api.session?.station ?? 'Loket',
        onBack: busy ? null : () => Navigator.pop(context),
        footer: ActionButton(
          busy
              ? 'Menunggu server…'
              : needsCheck
              ? 'Cek status pembayaran'
              : frozen != null
              ? 'Kirim ulang draf yang sama'
              : method == 'tunai'
              ? 'Konfirmasi bayar ${rupiah(total)}'
              : 'Simpan menunggu verifikasi',
          busy
              ? null
              : needsCheck
              ? checkStatus
              : (canPay || frozen != null ? pay : null),
        ),
        children: [
          Amount(
            widget.category == null ? 'Total tiket masuk' : 'Total parkir',
            rupiah(total),
            '${widget.count} $unit × ${rupiah(widget.price)}',
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (key, label) in [
                ('tunai', 'Tunai'),
                ('qris', 'QRIS'),
                ('transfer', 'Transfer'),
              ])
                if (widget.methods.contains(key) || method == key)
                  ChoiceChip(
                    label: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(label),
                    ),
                    selected: method == key,
                    onSelected: busy || frozen != null
                        ? null
                        : (_) => setState(() => method = key),
                  ),
            ],
          ),
          if (method == 'tunai') ...[
            TextField(
              controller: received,
              enabled: !busy && frozen == null,
              keyboardType: TextInputType.number,
              inputFormatters: [
                const ThousandsSeparatorInputFormatter(maxDigits: 11),
              ],
              style: const TextStyle(fontSize: 17),
              decoration: InputDecoration(
                labelText: 'Tunai diterima',
                prefixText: 'Rp ',
                errorText: cash != null && cash! < total
                    ? 'Kurang ${rupiah(total - cash!)}'
                    : null,
              ),
              onChanged: (_) => setState(() {}),
            ),
            _CashSuggestions(
              total: total,
              selected: cash,
              enabled: !busy && frozen == null,
              onSelected: frozen != null
                  ? null
                  : (amount) => setState(() {
                      _putCashAmount(received, amount);
                      message = null;
                    }),
            ),
            if ((cash ?? 0) >= total)
              Notice('Kembalian', rupiah(cash! - total)),
          ] else ...[
            TextField(
              controller: reference,
              enabled: !busy && frozen == null,
              maxLength: 100,
              decoration: const InputDecoration(
                labelText: 'Referensi pembayaran',
              ),
              onChanged: (_) => setState(() {}),
            ),
            const Notice(
              'Dana perlu diverifikasi',
              'Menunggu verifikasi Owner.',
              kind: 'warning',
            ),
          ],
          if (needsCheck)
            const Notice(
              'Hasil pembayaran belum diketahui',
              'Cek draf yang sama sebelum mencatat atau menerima pembayaran lagi.',
              kind: 'warning',
            ),
          if (message != null)
            Notice(
              rejected ? 'Periksa pembayaran' : 'Informasi draf',
              message!,
              kind: rejected ? 'error' : 'warning',
            ),
          if (busy) const LinearProgressIndicator(),
        ],
      ),
    ),
  );
}

class ReceiptPage extends StatefulWidget {
  const ReceiptPage(this.api, this.ticket, {super.key});
  final Api api;
  final Ticket ticket;
  @override
  State<ReceiptPage> createState() => _ReceiptPageState();
}

class _ReceiptPageState extends State<ReceiptPage> {
  late Ticket ticket = widget.ticket;
  bool working = false;
  String? printInfo;

  static const paper = PdfPageFormat(
    58 * PdfPageFormat.mm,
    124 * PdfPageFormat.mm,
    marginAll: 4 * PdfPageFormat.mm,
  );

  static Future<pw.Document> createDocument(Ticket ticket, bool reprint) async {
    final document = pw.Document();
    final siteName = ticket.data['siteName'] as String? ?? 'Tiket Wisata';
    final siteAddress = ticket.data['siteAddress'] as String? ?? '';
    document.addPage(
      pw.Page(
        pageFormat: paper,
        build: (_) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.center,
          children: [
            if (reprint) ...[
              pw.Text(
                'SALINAN - cetak ulang ke-${ticket.printCount + 1}',
                textAlign: pw.TextAlign.center,
                style: pw.TextStyle(
                  fontSize: 9,
                  fontWeight: pw.FontWeight.bold,
                ),
              ),
              pw.SizedBox(height: 4),
            ],
            pw.Text(
              siteName,
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold),
            ),
            if (siteAddress.isNotEmpty)
              pw.Text(
                siteAddress,
                textAlign: pw.TextAlign.center,
                style: const pw.TextStyle(fontSize: 8),
              ),
            pw.SizedBox(height: 4),
            pw.Text(
              ticket.category == null ? 'TIKET MASUK' : 'BUKTI PARKIR',
              textAlign: pw.TextAlign.center,
              style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
            ),
            pw.SizedBox(height: 6),
            pw.Text(ticket.number, textAlign: pw.TextAlign.center),
            pw.Text(timeWib(ticket.createdAt), textAlign: pw.TextAlign.center),
            if (ticket.category != null)
              pw.Text(
                'Kategori: ${ticket.category}',
                textAlign: pw.TextAlign.center,
              ),
            pw.Text(
              '${ticket.quantity} ${ticket.unit} x ${rupiah(ticket.unitPrice)}',
              textAlign: pw.TextAlign.center,
            ),
            pw.Text(
              '${ticket.methodLabel} - ${rupiah(ticket.total)}',
              textAlign: pw.TextAlign.center,
            ),
            pw.SizedBox(height: 10),
            if (ticket.token != null) ...[
              pw.Center(
                child: pw.BarcodeWidget(
                  barcode: pw.Barcode.qrCode(),
                  data: ticket.token!,
                  width: 105,
                  height: 105,
                ),
              ),
              pw.SizedBox(height: 8),
              pw.Text(
                'Masuk bersama. Berlaku satu kali.',
                textAlign: pw.TextAlign.center,
              ),
            ] else
              pw.Text(
                'Bukti parkir. Bukan tiket masuk.',
                textAlign: pw.TextAlign.center,
              ),
          ],
        ),
      ),
    );
    return document;
  }

  Future<void> _record(Ticket current, String result, String message) async {
    var next = current;
    try {
      next = await widget.api.recordPrint(current.number, result);
    } on Failure {
      // The print outcome is still shown even if its log could not be saved.
    }
    if (mounted) {
      setState(() {
        ticket = next;
        printInfo = message;
      });
    }
  }

  Future<void> printTicket() async {
    if (working || !ticket.paid) return;
    setState(() {
      working = true;
      printInfo = null;
    });
    final current = ticket;
    final reprint = current.printCount > 0;
    try {
      final document = await _ReceiptPageState.createDocument(current, reprint);
      if (kIsWeb) {
        await FileSaver.instance.saveFile(
          name: current.number,
          fileExtension: 'pdf',
          mimeType: MimeType.pdf,
          bytes: await document.save(),
        );
        await _record(
          current,
          'downloaded',
          reprint
              ? 'Salinan PDF struk diunduh. Cetak ulang memakai QR yang sama.'
              : 'PDF struk diunduh. Buka dan cetak dengan printer; QR tidak berubah.',
        );
        return;
      }
      final sentDirectly = await _printNativeReceipt(const {}, [
        current,
      ], reprint: reprint);
      final sentBitmap = sentDirectly
          ? true
          : await _printWithInnerPrinter(document);
      final sent = sentBitmap
          ? true
          : await Printing.layoutPdf(
              name: '${current.number}.pdf',
              format: paper,
              onLayout: (_) => document.save(),
            );
      await _record(
        current,
        sent ? 'sent' : 'cancelled',
        sentDirectly
            ? 'Struk dikirim langsung ke InnerPrinter.'
            : sent
            ? 'Perintah dikirim ke sistem cetak. Periksa hasil fisik; cetak ulang memakai QR yang sama.'
            : 'Proses cetak dibatalkan. Pembayaran dan QR tidak berubah.',
      );
    } catch (_) {
      await _record(
        current,
        'failed',
        'Cetak belum berhasil. Periksa printer atau coba lagi menggunakan QR yang sama.',
      );
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ticket = this.ticket;
    return Scaffold(
      backgroundColor: canvas,
      body: PageBody(
        title: ticket.paid ? 'Pembayaran lunas' : 'Menunggu verifikasi',
        subtitle: '${ticket.number} · ${timeWib(ticket.createdAt)}',
        footer: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (ticket.paid) ...[
              ActionButton(
                working
                    ? 'Menyiapkan struk…'
                    : kIsWeb
                    ? (ticket.printCount > 0
                          ? 'Unduh ulang struk PDF'
                          : 'Unduh struk PDF')
                    : (ticket.printCount > 0
                          ? 'Cetak ulang struk'
                          : 'Cetak struk'),
                working ? null : printTicket,
              ),
              const SizedBox(height: 8),
            ],
            ActionButton(
              'Kembali ke loket',
              () => Navigator.pop(context),
              secondary: ticket.paid,
            ),
          ],
        ),
        children: [
          Notice(
            ticket.paid
                ? (ticket.category != null
                      ? 'Parkir lunas'
                      : ticket.usedAt == null
                      ? 'Tiket belum digunakan'
                      : 'Tiket sudah digunakan')
                : 'Dana belum terkonfirmasi',
            ticket.paid
                ? (ticket.category != null
                      ? 'Bukti parkir ini tidak berlaku sebagai tiket masuk.'
                      : 'Seluruh ${ticket.quantity} orang harus masuk bersama. QR hanya sah satu kali.')
                : 'Pembayaran ${ticket.methodLabel} tersimpan sebagai tertunda.${ticket.category == null ? ' QR belum diterbitkan.' : ''}',
            kind: ticket.paid ? 'info' : 'warning',
          ),
          Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ticket.category == null
                      ? 'Wisata · Tiket masuk rombongan'
                      : 'Bukti parkir · ${ticket.category}',
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '${ticket.quantity} ${ticket.unit} × ${rupiah(ticket.unitPrice)} · ${ticket.methodLabel}',
                ),
                Text(
                  'Total ${rupiah(ticket.total)}',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                if (ticket.printCount > 0)
                  Text(
                    'Struk sudah dicetak/diunduh ${ticket.printCount} kali. Cetak ulang memakai QR yang sama.',
                    style: const TextStyle(color: muted, fontSize: 13),
                  ),
                if (ticket.token != null) ...[
                  const SizedBox(height: 12),
                  Semantics(
                    label: 'QR masuk untuk ${ticket.quantity} orang',
                    child: QrImageView(data: ticket.token!, size: 170),
                  ),
                  TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: ticket.token!),
                      );
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Data QR disalin.')),
                        );
                      }
                    },
                    icon: const Icon(Icons.copy, size: 18),
                    label: const Text('Salin data QR'),
                  ),
                ],
              ],
            ),
          ),
          if (printInfo != null) Notice('Status cetak', printInfo!),
        ],
      ),
    );
  }
}

package id.wisata.wisata

import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import com.github.senraise_printer.service.SenraiseCallback
import com.github.senraise_printer.service.SenraisePrinterManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import recieptservice.com.recieptservice.PrinterInterface
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "id.wisata/inner_printer"
        private const val CONNECT_TIMEOUT_MS = 5000L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val printerExecutor = Executors.newSingleThreadExecutor()
    private val pendingPrints = mutableListOf<PendingPrint>()

    @Volatile
    private var printer: PrinterInterface? = null
    private var printerBound = false

    private class PendingPrint(
        val image: ByteArray,
        val result: MethodChannel.Result,
    ) {
        lateinit var timeout: Runnable
    }

    private val printerCallback = object : SenraiseCallback() {
        override fun onConnected(service: PrinterInterface) {
            printer = service
            val queued = pendingPrints.toList()
            pendingPrints.clear()
            queued.forEach { request ->
                mainHandler.removeCallbacks(request.timeout)
                dispatchPrint(service, request.image, request.result)
            }
        }

        override fun onDisconnected() {
            printer = null
            printerBound = false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "printReceipt" -> {
                        val receipt = call.arguments as? Map<*, *>
                        if (receipt == null || receipt["tickets"] !is List<*>) {
                            result.error("invalid_receipt", "Data struk tidak valid.", null)
                        } else {
                            printReceipt(receipt, result)
                        }
                    }
                    "printShiftSummary" -> {
                        val report = call.arguments as? Map<*, *>
                        if (report == null || report["id"] == null) {
                            result.error("invalid_report", "Ringkasan shift tidak valid.", null)
                        } else {
                            printShiftSummary(report, result)
                        }
                    }
                    "printBitmap" -> {
                        val image = call.arguments as? ByteArray
                        if (image == null || image.isEmpty()) {
                            result.error("invalid_image", "Struk kosong.", null)
                        } else {
                            printBitmap(image, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        bindPrinter()
    }

    private fun printShiftSummary(report: Map<*, *>, result: MethodChannel.Result) {
        val service = printer
        if (service == null) {
            bindPrinter()
            result.error(
                "inner_printer_unavailable",
                "InnerPrinter belum tersambung.",
                null,
            )
            return
        }
        printerExecutor.execute {
            try {
                fun value(key: String): String = report[key]?.toString() ?: "—"
                service.setAlignment(1)
                service.setTextBold(true)
                service.setTextSize(25f)
                service.printText("LAPORAN SHIFT\n")
                service.setTextBold(false)
                service.setTextSize(18f)
                service.printText("${value("station")} · ${value("cashier")}\n")
                service.printText("${value("id")}\n")
                service.printText("Buka ${value("openedAt")}\n")
                service.printText("Tutup ${value("closedAt")}\n")
                service.printText("--------------------------------\n")
                service.printText("Kas awal       ${value("openingCash")}\n")
                service.printText("Kas seharusnya ${value("expectedCash")}\n")
                service.setTextBold(true)
                service.printText("Kas dihitung   ${value("closingCash")}\n")
                service.setTextBold(false)
                service.printText("Selisih        ${value("variance")}\n")
                service.printText("--------------------------------\n")
                service.printText("Transaksi      ${value("sales")}\n")
                service.printText("Jumlah tiket   ${value("tickets")}\n")
                service.printText("Tunai          ${value("cashIncome")}\n")
                service.printText("QRIS           ${value("qrisIncome")}\n")
                service.printText("Transfer       ${value("transferIncome")}\n")
                service.setTextBold(true)
                service.printText("TOTAL          ${value("totalIncome")}\n")
                service.setTextBold(false)
                service.nextLine(3)
                mainHandler.post { result.success(true) }
            } catch (error: Exception) {
                mainHandler.post {
                    result.error(
                        "inner_printer_failed",
                        "Gagal mencetak ringkasan shift.",
                        error.message,
                    )
                }
            }
        }
    }

    private fun printReceipt(receipt: Map<*, *>, result: MethodChannel.Result) {
        val service = printer
        if (service == null) {
            bindPrinter()
            result.error(
                "inner_printer_unavailable",
                "InnerPrinter belum tersambung.",
                null,
            )
            return
        }
        printerExecutor.execute {
            try {
                fun value(row: Map<*, *>, key: String, fallback: String = ""): String =
                    row[key]?.toString() ?: fallback

                val tickets = (receipt["tickets"] as List<*>).filterIsInstance<Map<*, *>>()
                if (tickets.isEmpty()) throw IllegalArgumentException("Struk kosong.")
                service.setAlignment(1)
                service.setTextSize(24f)
                service.setTextBold(true)
                service.printText(value(receipt, "siteName", "Tiket Wisata") + "\n")
                service.setTextBold(false)
                service.setTextSize(19f)
                val address = value(receipt, "siteAddress")
                if (address.isNotBlank()) service.printText("$address\n")
                val orderNo = value(receipt, "orderNo")
                if (orderNo.isNotBlank()) {
                    service.setTextBold(true)
                    service.printText("ORDER $orderNo\n")
                    service.setTextBold(false)
                }
                service.printText(value(receipt, "createdAt") + "\n")
                if (receipt["reprint"] == true) service.printText("SALINAN\n")
                service.printText("--------------------------------\n")

                for (ticket in tickets) {
                    val category = value(ticket, "category", "Tiket masuk")
                    service.setTextBold(true)
                    service.printText(
                        "$category · ${value(ticket, "quantity", "1")} ${value(ticket, "unit", "orang")}\n",
                    )
                    service.setTextBold(false)
                    service.printText(
                        "${value(ticket, "unitPrice")} × ${value(ticket, "quantity", "1")} = ${value(ticket, "total")}\n",
                    )
                    service.printText(value(ticket, "number") + "\n")
                    val token = value(ticket, "token")
                    if (token.isNotBlank()) {
                        service.printQRCode(token, 8, 2)
                        service.printText("\nQR tiket · berlaku satu kali\n")
                    }
                    service.nextLine(1)
                }

                service.printText("--------------------------------\n")
                service.setTextSize(22f)
                service.setTextBold(true)
                service.printText("TOTAL ${value(receipt, "total")}\n")
                service.setTextBold(false)
                service.setTextSize(19f)
                service.printText(value(receipt, "methodLabel") + "\n")
                val qrisAmount = value(receipt, "qrisAmount")
                if (qrisAmount.isNotBlank()) service.printText("Tagihan QRIS $qrisAmount\n")
                val received = value(receipt, "receivedTotal")
                if (received.isNotBlank()) service.printText("Tunai $received\n")
                val change = value(receipt, "change")
                if (change.isNotBlank() && change != "0") service.printText("Kembalian $change\n")
                service.nextLine(3)
                result.success(true)
            } catch (error: Exception) {
                result.error(
                    "inner_printer_failed",
                    "Gagal mengirim struk ke printer.",
                    error.message,
                )
            }
        }
    }

    private fun printBitmap(image: ByteArray, result: MethodChannel.Result) {
        printer?.let { service ->
            dispatchPrint(service, image, result)
            return
        }

        val request = PendingPrint(image, result)
        request.timeout = Runnable {
            if (pendingPrints.remove(request)) {
                result.error(
                    "inner_printer_unavailable",
                    "InnerPrinter belum tersambung.",
                    null,
                )
            }
        }
        pendingPrints.add(request)
        mainHandler.postDelayed(request.timeout, CONNECT_TIMEOUT_MS)

        if (!bindPrinter() && pendingPrints.remove(request)) {
            mainHandler.removeCallbacks(request.timeout)
            result.error(
                "inner_printer_unavailable",
                "Layanan InnerPrinter tidak ditemukan di perangkat ini.",
                null,
            )
        }
    }

    private fun bindPrinter(): Boolean {
        if (printer != null || printerBound) return true
        return try {
            printerBound = SenraisePrinterManager.getInstance()
                .bindService(applicationContext, printerCallback)
            printerBound
        } catch (_: Exception) {
            printerBound = false
            false
        }
    }

    private fun dispatchPrint(
        service: PrinterInterface,
        image: ByteArray,
        result: MethodChannel.Result,
    ) {
        printerExecutor.execute {
            val bitmap = BitmapFactory.decodeByteArray(image, 0, image.size)
            if (bitmap == null) {
                mainHandler.post {
                    result.error("invalid_image", "Struk tidak dapat dibaca.", null)
                }
                return@execute
            }
            try {
                service.setAlignment(1)
                service.printBitmap(bitmap)
                service.nextLine(3)
                mainHandler.post { result.success(true) }
            } catch (error: Exception) {
                mainHandler.post {
                    result.error(
                        "inner_printer_failed",
                        "Gagal mengirim struk ke printer.",
                        error.message,
                    )
                }
            } finally {
                bitmap.recycle()
            }
        }
    }

    override fun onDestroy() {
        pendingPrints.toList().forEach { request ->
            mainHandler.removeCallbacks(request.timeout)
            request.result.error("inner_printer_unavailable", "Aplikasi ditutup.", null)
        }
        pendingPrints.clear()
        if (printerBound) {
            try {
                SenraisePrinterManager.getInstance()
                    .unBindService(applicationContext, printerCallback)
            } catch (_: Exception) {
                // The printer service may already have disconnected.
            }
        }
        printerExecutor.shutdown()
        super.onDestroy()
    }
}

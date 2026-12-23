<?php

namespace App\Services;

use App\Models\GoodTransferCheckHeader;
use App\Models\GoodTransferCheckScanLog;
use App\Models\User;
use App\Models\WarehouseCheckHeader;
use App\Models\WarehouseCheckScanLog;
use Illuminate\Support\Facades\DB;

trait AllocatesBarcodeScans
{
    private function allocateScan(
        WarehouseCheckHeader|GoodTransferCheckHeader $header,
        User $checker,
        string $barcode,
        object $resolved
    ): array {
        $itemCode = trim((string) $resolved->item_code);
        $uomCode = $resolved->uom_code ? trim((string) $resolved->uom_code) : null;
        $ratio = (int) $resolved->ratio_qty;
        $invoice = $header instanceof WarehouseCheckHeader;
        $document = $invoice ? 'invoice' : 'Good Transfer';

        $result = DB::connection('apphub')->transaction(function () use (
            $header, $checker, $barcode, $itemCode, $uomCode, $ratio, $invoice, $document
        ) {
            $locked = $header::query()->whereKey($header->id)->lockForUpdate()->firstOrFail();
            $this->assertCheckerOwnsDraft($locked, $checker);
            $lines = $locked->details()->where('item_code', $itemCode)
                ->orderBy('source_detail_id')->orderBy('id')->lockForUpdate()->get();

            if ($lines->isEmpty()) {
                $this->logError($locked, $barcode, $itemCode, $uomCode,
                    $invoice ? 'ITEM_NOT_IN_INVOICE' : 'ITEM_NOT_IN_TRANSFER',
                    "Item dari barcode tidak ada di $document.", $checker);
                return ['error' => "Item tidak ada di $document. Salah scan sudah dicatat."];
            }

            // Plan in base units before writing any detail, including after partial manual checks.
            $remaining = $ratio;
            $changes = [];
            $missingRatio = null;
            foreach ($lines as $line) {
                if ($line->status !== 'PENDING') {
                    continue;
                }
                if ($line->expected_base_qty === null) {
                    $missingRatio ??= $line;
                    continue;
                }
                $current = (float) $line->scanned_base_qty;
                $space = round((float) $line->expected_base_qty - $current, 4);
                if ($space <= 0 || $remaining <= 0) {
                    continue;
                }
                $part = min($remaining, $space);
                $changes[] = [$line, round($current + $part, 4), $part == $space];
                $remaining = round($remaining - $part, 4);
                if ($remaining <= 0) {
                    break;
                }
            }

            if ($ratio <= 0 || ($remaining > 0 && $missingRatio)) {
                return [
                    'accepted' => false,
                    'requires_override' => true,
                    'message' => ($ratio <= 0 ? 'Ratio barcode' : "Ratio UOM di $document")
                        . ' tidak tersedia. Gunakan Supervisor Override.',
                    'line' => $ratio <= 0 ? $lines->firstWhere('status', 'PENDING') : $missingRatio,
                    'complete' => false,
                ];
            }

            if ($remaining > 0) {
                $this->logError($locked, $barcode, $itemCode, $uomCode, 'OVER_QTY',
                    'Quantity item sudah terpenuhi atau scan melebihi kebutuhan.', $checker);
                return ['error' => 'Qty scan melebihi total sisa item. Salah scan sudah dicatat.'];
            }

            $updated = [];
            $time = now();
            foreach ($changes as [$line, $qty, $done]) {
                if (!$line->update([
                    'scanned_base_qty' => $qty,
                    'status' => $done ? 'OK' : 'PENDING',
                    'completed_at' => $done ? $time : null,
                ])) {
                    throw new \RuntimeException('Gagal menyimpan hasil scan.');
                }
                $updated[] = [
                    'id' => $line->id,
                    'scanned_base_qty' => $qty,
                    'expected_base_qty' => (float) $line->expected_base_qty,
                    'status' => $line->status,
                ];
            }

            // One physical scan, one integer barcode ratio. Anchor to its first affected detail.
            $log = $invoice ? WarehouseCheckScanLog::class : GoodTransferCheckScanLog::class;
            $log::create([
                'check_header_id' => $locked->id,
                'check_detail_id' => $updated[0]['id'],
                'barcode' => $barcode,
                'item_code' => $itemCode,
                'uom_code' => $uomCode,
                'ratio_qty' => $ratio,
                'checker_user_id' => $checker->id,
                'scanned_at' => $time,
            ]);

            return [
                'accepted' => true,
                'requires_override' => false,
                'message' => count($updated) > 1
                    ? 'Scan diterima untuk '.count($updated).' baris.'
                    : ($done ? 'Baris selesai.' : 'Scan diterima.'),
                'line' => $line,
                'lines' => $updated,
                'complete' => $this->isReadyToFinalize($locked),
            ];
        });

        // Commit the error log before returning HTTP 422.
        if (isset($result['error'])) {
            throw new \RuntimeException($result['error']);
        }
        return $result;
    }
}

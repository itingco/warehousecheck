<?php

namespace Tests\Feature;

use App\Models\WarehouseCheckHeader;
use Illuminate\Support\Carbon;
use Tests\TestCase;

class WarehouseTimezoneTest extends TestCase
{
    public function test_warehouse_uses_wib_for_clock_and_sql_bindings(): void
    {
        $this->assertSame('Asia/Jakarta', config('app.timezone'));
        $this->assertSame('Asia/Jakarta', date_default_timezone_get());

        Carbon::setTestNow(Carbon::parse('2026-12-04 18:30:00', 'UTC'));
        try {
            $this->assertSame('2026-12-05 01:30:00 +07:00', now()->format('Y-m-d H:i:s P'));
            $this->assertSame('2026-12-05 03:30:00', now()->addMinutes(120)->format('Y-m-d H:i:s'));
            $model = new WarehouseCheckHeader();
            $this->assertSame('2026-12-05 01:30:00', $model->freshTimestamp()->format('Y-m-d H:i:s'));
            foreach (['apphub', 'as_ingco', 'as_smi'] as $name) {
                $connection = app('db')->connection($name);
                $this->assertSame('2026-12-05 01:30:00', substr($connection->prepareBindings([now()])[0], 0, 19));
            }
        } finally {
            Carbon::setTestNow();
        }
    }
}

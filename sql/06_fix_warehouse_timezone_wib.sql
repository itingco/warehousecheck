/* Warehouse Check - UTC -> WIB historical correction (SQL Server 2016+).
   1. Backup all 3 databases; stop Warehouse Check and any ERP processes writing
      CheckedDateTime. Select actual AppHub database in SSMS (DB_AppHub / APP_HUB).
   2. Set both boundaries to the VERIFIED OLD UTC storage period [from, until).
      Capture SYSUTCDATETIME() at shutdown of the old UTC app as the upper bound.
      Do not include any previously corrected or already-WIB data.
   3. Run with @Apply=0, review counts, sample values and every ERP exception.
   4. Run entire script with @Apply=1 only after approval. All changes are atomic.
      A one-time ledger prevents repeating the correction. No automatic retry.
   5. Install new config, clear Laravel cache, restart workers, resume operation.
   Assumes both ERP databases are on this SQL Server and names are AS_INGCO/AS_SMI.
   ERP candidates must match completed AppHub header ID, number, company, checker
   and time (ERP write precedes source_updated_at by <=10 seconds, 1s rounding).
   Business document dates, non-check ERP records and other apps are untouched.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @FromUtc datetime2(7) = NULL;  -- e.g. '2026-11-01T00:00:00' (example only)
DECLARE @UntilUtc datetime2(7) = NULL; -- UTC cutover time captured at shutdown
DECLARE @Apply bit = 0;                -- 0 = preview; 1 = COMMIT
DECLARE @AllowSkippedERP bit = 0;      -- 1 ONLY after reviewing unmatched ERP rows
DECLARE @IncludeWarehouseUsers bit = 1; -- set 0 if user dates are not known to be UTC
DECLARE @BatchKey nvarchar(100) = N'warehousecheck_utc_to_wib_v1';

IF @@TRANCOUNT <> 0 THROW 51000, 'Run in a new SSMS session with no open transaction.', 1;
IF UPPER(DB_NAME()) NOT IN ('DB_APPHUB','APP_HUB','APPHUB')
    THROW 51001, 'Select the actual AppHub database before running.', 1;
IF @FromUtc IS NULL OR @UntilUtc IS NULL OR @FromUtc >= @UntilUtc OR @UntilUtc > SYSUTCDATETIME()
    THROW 51002, 'Enter verified UTC start and end dates; end must not be in future.', 1;
IF DB_ID(N'AS_INGCO') IS NULL OR DB_ID(N'AS_SMI') IS NULL
    THROW 51003, 'Both ERP databases must exist and be accessible.', 1;

SELECT DB_NAME() AS AppHubDatabase, SYSUTCDATETIME() AS CurrentUTC,
       DATEADD(hour,7,SYSUTCDATETIME()) AS CurrentWIB,
       SYSDATETIMEOFFSET() AS SqlServerClock, @FromUtc AS OldUtcFrom,
       @UntilUtc AS OldUtcUntilExclusive, @Apply AS ApplyChanges;

DROP TABLE IF EXISTS #WcTables;
DROP TABLE IF EXISTS #WcColumns;
DROP TABLE IF EXISTS #WcSummary;
DROP TABLE IF EXISTS #WcSamples;
DROP TABLE IF EXISTS #WcERPHeaders;
DROP TABLE IF EXISTS #WcERPReview;

CREATE TABLE #WcTables (TableName sysname COLLATE DATABASE_DEFAULT PRIMARY KEY, EventColumns varchar(200), Required bit);
INSERT #WcTables VALUES
 ('warehouse_users','created_at,updated_at',1),
 ('warehouse_check_headers','started_at,completed_at,source_updated_at,created_at,updated_at',1),
 ('warehouse_check_details','completed_at,created_at,updated_at',1),
 ('warehouse_check_scan_logs','scanned_at,created_at,updated_at',1),
 ('warehouse_check_scan_errors','scanned_at,created_at,updated_at',1),
 ('warehouse_check_overrides','overridden_at,created_at,updated_at',1),
 ('supervisor_otps','generated_at,expires_at,revoked_at,created_at,updated_at',1),
 ('good_transfer_check_headers','started_at,completed_at,source_updated_at,created_at,updated_at',1),
 ('good_transfer_check_details','completed_at,created_at,updated_at',1),
 ('good_transfer_check_scan_logs','scanned_at,created_at,updated_at',1),
 ('good_transfer_check_scan_errors','scanned_at,created_at,updated_at',1),
 ('good_transfer_check_overrides','overridden_at,created_at,updated_at',1),
 ('warehouse_check_manual_photos','created_at',0);
IF @IncludeWarehouseUsers = 0 DELETE #WcTables WHERE TableName = 'warehouse_users';

CREATE TABLE #WcColumns (TableName sysname COLLATE DATABASE_DEFAULT, ColumnName sysname COLLATE DATABASE_DEFAULT, FilterColumn sysname COLLATE DATABASE_DEFAULT, PRIMARY KEY(TableName, ColumnName));
-- Explicit allowlist, not a scan of every datetime in AppHub.
INSERT #WcColumns
SELECT t.TableName, v.Col, CASE WHEN v.Col='expires_at' THEN 'generated_at' ELSE v.Col END
FROM #WcTables t CROSS APPLY (VALUES ('created_at'),('updated_at'),('started_at'),('completed_at'),('source_updated_at'),('scanned_at'),('overridden_at'),('generated_at'),('expires_at'),('revoked_at')) v(Col)
WHERE CHARINDEX(','+v.Col+',',','+t.EventColumns+',')>0;

IF EXISTS (SELECT 1 FROM #WcTables WHERE Required=1 AND OBJECT_ID(N'dbo.'+QUOTENAME(TableName),'U') IS NULL)
BEGIN
    SELECT TableName AS MissingRequiredTable FROM #WcTables WHERE Required=1 AND OBJECT_ID(N'dbo.'+QUOTENAME(TableName),'U') IS NULL;
    THROW 51004, 'Required Warehouse Check tables missing. Verify schema/version.', 1;
END;
SELECT TableName AS OptionalTableNotInstalled FROM #WcTables WHERE Required=0 AND OBJECT_ID(N'dbo.'+QUOTENAME(TableName),'U') IS NULL;
DELETE c FROM #WcColumns c WHERE OBJECT_ID(N'dbo.'+QUOTENAME(c.TableName),'U') IS NULL;
IF EXISTS (SELECT 1 FROM #WcColumns c WHERE NOT EXISTS (
    SELECT 1 FROM sys.columns sc WHERE sc.object_id=OBJECT_ID(N'dbo.'+QUOTENAME(c.TableName),'U')
      AND sc.name=c.ColumnName AND sc.system_type_id IN (42,58,61) AND sc.is_computed=0))
BEGIN
    SELECT c.* FROM #WcColumns c WHERE NOT EXISTS (SELECT 1 FROM sys.columns sc WHERE sc.object_id=OBJECT_ID(N'dbo.'+QUOTENAME(c.TableName),'U') AND sc.name=c.ColumnName AND sc.system_type_id IN (42,58,61) AND sc.is_computed=0);
    THROW 51005, 'Missing or unsupported AppHub datetime column. No changes made.', 1;
END;

CREATE TABLE #WcSummary (TableName sysname, ColumnName sysname, CandidateCount bigint, UpdatedCount bigint NULL);
CREATE TABLE #WcSamples (TableName sysname, ColumnName sysname, RowID bigint, OldValue datetime2(7), NewValue datetime2(7));
CREATE TABLE #WcERPHeaders (
    Company varchar(10) COLLATE DATABASE_DEFAULT, SourceDatabase nvarchar(100) COLLATE DATABASE_DEFAULT,
    DocumentType varchar(12) COLLATE DATABASE_DEFAULT, HeaderID bigint, DocumentID bigint,
    DocumentNumber nvarchar(100) COLLATE DATABASE_DEFAULT, CheckerName nvarchar(255) COLLATE DATABASE_DEFAULT,
    OldSourceTime datetime2(7), PRIMARY KEY(DocumentType,HeaderID));
CREATE TABLE #WcERPReview (
    Company varchar(10) COLLATE DATABASE_DEFAULT, SourceDatabase nvarchar(100) COLLATE DATABASE_DEFAULT,
    DocumentType varchar(12) COLLATE DATABASE_DEFAULT, HeaderID bigint, DocumentID bigint,
    DocumentNumber nvarchar(100) COLLATE DATABASE_DEFAULT, CheckerName nvarchar(255) COLLATE DATABASE_DEFAULT,
    OldSourceTime datetime2(7), OldERPTime datetime2(7) NULL, ERPCheckedBy nvarchar(255) NULL,
    ReviewStatus varchar(40) NOT NULL, PRIMARY KEY(DocumentType,HeaderID));

DECLARE @Db sysname, @Company varchar(10), @Type varchar(12), @ErpTable sysname, @IdColumn sysname, @NumberColumn sysname;
DECLARE @Table sysname, @Col sysname, @Filter sysname, @Sql nvarchar(max), @Predicate nvarchar(max), @Qualified nvarchar(400), @Expected bigint, @Changed bigint, @LockResult int, @AlreadyRun bit=0;
DECLARE @LedgerObject nvarchar(200)=N'dbo.warehousecheck_timezone_correction_log';

BEGIN TRY
    BEGIN TRANSACTION;
    EXEC @LockResult=sys.sp_getapplock @Resource='warehousecheck_timezone_correction', @LockMode='Exclusive', @LockOwner='Transaction', @LockTimeout=10000;
    IF @LockResult<0 THROW 51006,'Could not acquire correction lock.',1;
    IF OBJECT_ID(@LedgerObject,'U') IS NOT NULL
    BEGIN
        EXEC sys.sp_executesql N'SELECT @found=CASE WHEN EXISTS (SELECT 1 FROM dbo.warehousecheck_timezone_correction_log WHERE batch_key=@key) THEN 1 ELSE 0 END',N'@key nvarchar(100),@found bit OUTPUT',@BatchKey,@AlreadyRun OUTPUT;
        IF @AlreadyRun=1 THROW 51007,'This UTC->WIB correction was already committed. Do not run it twice.',1;
    END;

    -- Read original AppHub values BEFORE shifting anything.
    INSERT #WcERPHeaders
    SELECT h.company,h.source_database,'invoice',h.id,h.invoice_id,h.invoice_number,u.name,h.source_updated_at
    FROM dbo.warehouse_check_headers h LEFT JOIN dbo.warehouse_users u ON u.id=h.checker_user_id
    WHERE h.status='COMPLETED' AND h.source_updated_at>=@FromUtc AND h.source_updated_at<@UntilUtc;
    INSERT #WcERPHeaders
    SELECT h.company,h.source_database,'transfer',h.id,h.mutation_id,h.mutation_number,u.name,h.source_updated_at
    FROM dbo.good_transfer_check_headers h LEFT JOIN dbo.warehouse_users u ON u.id=h.checker_user_id
    WHERE h.status='COMPLETED' AND h.source_updated_at>=@FromUtc AND h.source_updated_at<@UntilUtc;

    -- Build review list for ERP matches. Unknown company or database is never updated.
    INSERT #WcERPReview
    SELECT h.*,NULL,NULL,'UNEXPECTED_COMPANY_OR_DATABASE' FROM #WcERPHeaders h
    WHERE NOT ((h.Company='INGCO' AND h.SourceDatabase='AS_INGCO') OR (h.Company='SMI' AND h.SourceDatabase='AS_SMI'));

    DECLARE erp_cursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT * FROM (VALUES ('AS_INGCO','INGCO','invoice','AR_Invoices','InvoiceID','InvoiceNumber'),
                          ('AS_INGCO','INGCO','transfer','IC_Mutations','MutationID','MutationNumber'),
                          ('AS_SMI','SMI','invoice','AR_Invoices','InvoiceID','InvoiceNumber'),
                          ('AS_SMI','SMI','transfer','IC_Mutations','MutationID','MutationNumber')) v(DbName,Company,DocType,TableName,IdColumn,NumberColumn);
    OPEN erp_cursor;
    FETCH NEXT FROM erp_cursor INTO @Db,@Company,@Type,@ErpTable,@IdColumn,@NumberColumn;
    WHILE @@FETCH_STATUS=0
    BEGIN
        SET @Qualified=QUOTENAME(@Db)+N'.dbo.'+QUOTENAME(@ErpTable);
        SET @Sql=N'IF NOT EXISTS (SELECT 1 FROM '+QUOTENAME(@Db)+N'.sys.columns c JOIN '+QUOTENAME(@Db)+N'.sys.tables t ON t.object_id=c.object_id JOIN '+QUOTENAME(@Db)+N'.sys.schemas s ON s.schema_id=t.schema_id WHERE s.name=''dbo'' AND t.name=@table AND c.name=''CheckedDateTime'' AND c.system_type_id IN (42,58,61) AND c.is_computed=0) THROW 51008,''ERP CheckedDateTime missing or unsupported type.'',1;';
        EXEC sys.sp_executesql @Sql,N'@table sysname',@ErpTable;
        SET @Sql=N'INSERT #WcERPReview
        SELECT h.*,CONVERT(datetime2(7),e.CheckedDateTime),CONVERT(nvarchar(255),e.CheckedBy),
        CASE WHEN e.'+QUOTENAME(@IdColumn)+N' IS NULL THEN ''ERP_NOT_FOUND''
             WHEN h.CheckerName IS NULL OR NULLIF(LTRIM(RTRIM(h.CheckerName)),'''') IS NULL THEN ''CHECKER_NOT_FOUND''
             WHEN e.CheckedBy IS NULL OR LTRIM(RTRIM(CONVERT(nvarchar(255),e.CheckedBy))) COLLATE DATABASE_DEFAULT <> LTRIM(RTRIM(LEFT(h.CheckerName,30))) THEN ''CHECKER_MISMATCH''
             WHEN e.'+QUOTENAME(@NumberColumn)+N' IS NULL OR LTRIM(RTRIM(CONVERT(nvarchar(100),e.'+QUOTENAME(@NumberColumn)+N'))) COLLATE DATABASE_DEFAULT <> LTRIM(RTRIM(h.DocumentNumber)) THEN ''DOCUMENT_NUMBER_MISMATCH''
             WHEN (SELECT COUNT_BIG(*) FROM #WcERPHeaders x WHERE x.Company=h.Company AND x.DocumentType=h.DocumentType AND x.DocumentID=h.DocumentID)>1 THEN ''DUPLICATE_APPHUB_HEADER''
             WHEN e.CheckedDateTime IS NULL THEN ''ERP_TIME_NULL''
             WHEN e.CheckedDateTime<@from OR e.CheckedDateTime>=@until THEN ''ERP_TIME_OUTSIDE_RANGE''
             WHEN DATEDIFF_BIG(millisecond,CONVERT(datetime2(7),e.CheckedDateTime),h.OldSourceTime) BETWEEN -1000 AND 10000 THEN ''MATCH_UTC''
             ELSE ''TIME_MISMATCH'' END
        FROM #WcERPHeaders h LEFT JOIN '+@Qualified+N' e ON e.'+QUOTENAME(@IdColumn)+N'=h.DocumentID
        WHERE h.Company=@company AND h.SourceDatabase=@db AND h.DocumentType=@type;';
        EXEC sys.sp_executesql @Sql,N'@company varchar(10),@db sysname,@type varchar(12),@from datetime2(7),@until datetime2(7)',@Company,@Db,@Type,@FromUtc,@UntilUtc;
        FETCH NEXT FROM erp_cursor INTO @Db,@Company,@Type,@ErpTable,@IdColumn,@NumberColumn;
    END;
    CLOSE erp_cursor; DEALLOCATE erp_cursor;

    SELECT Company,DocumentType,ReviewStatus,COUNT_BIG(*) AS Documents FROM #WcERPReview GROUP BY Company,DocumentType,ReviewStatus ORDER BY Company,DocumentType,ReviewStatus;
    SELECT *,CASE WHEN ReviewStatus='MATCH_UTC' THEN DATEADD(hour,7,OldERPTime) END AS ProposedERPTime FROM #WcERPReview ORDER BY Company,DocumentType,HeaderID;

    -- Collect preview before any AppHub updates; OTP expiry uses generated_at.
    DECLARE app_preview CURSOR LOCAL FAST_FORWARD FOR SELECT TableName,ColumnName,FilterColumn FROM #WcColumns ORDER BY TableName,CASE WHEN ColumnName='expires_at' THEN 0 ELSE 1 END,ColumnName;
    OPEN app_preview; FETCH NEXT FROM app_preview INTO @Table,@Col,@Filter;
    WHILE @@FETCH_STATUS=0
    BEGIN
        SET @Qualified=N'dbo.'+QUOTENAME(@Table);
        SET @Predicate=QUOTENAME(@Filter)+N'>=@from AND '+QUOTENAME(@Filter)+N'<@until AND '+QUOTENAME(@Col)+N' IS NOT NULL';
        SET @Sql=N'SELECT @count=COUNT_BIG(*) FROM '+@Qualified+N' WHERE '+@Predicate+N'; INSERT #WcSamples SELECT TOP (5) @t,@c,id,CONVERT(datetime2(7),'+QUOTENAME(@Col)+N'),DATEADD(hour,7,CONVERT(datetime2(7),'+QUOTENAME(@Col)+N')) FROM '+@Qualified+N' WHERE '+@Predicate+N' ORDER BY id DESC;';
        EXEC sys.sp_executesql @Sql,N'@from datetime2(7),@until datetime2(7),@t sysname,@c sysname,@count bigint OUTPUT',@FromUtc,@UntilUtc,@Table,@Col,@Expected OUTPUT;
        INSERT #WcSummary VALUES(@Table,@Col,@Expected,NULL);
        FETCH NEXT FROM app_preview INTO @Table,@Col,@Filter;
    END;
    CLOSE app_preview; DEALLOCATE app_preview;
    SELECT * FROM #WcSummary ORDER BY TableName,ColumnName;
    SELECT * FROM #WcSamples ORDER BY TableName,ColumnName,RowID DESC;

    IF @Apply=0
    BEGIN
        ROLLBACK TRANSACTION;
        SELECT 'PREVIEW ONLY - nothing changed' AS Result;
        RETURN;
    END;
    IF @AllowSkippedERP=0 AND EXISTS (SELECT 1 FROM #WcERPReview WHERE ReviewStatus<>'MATCH_UTC')
        THROW 51009,'ERP exceptions exist. Review them before approving skipped records.',1;
    IF NOT EXISTS (SELECT 1 FROM #WcSummary WHERE CandidateCount>0)
       AND NOT EXISTS (SELECT 1 FROM #WcERPReview WHERE ReviewStatus='MATCH_UTC')
        THROW 51010,'No candidate records. Correction not committed.',1;

    -- ERP first, using exact old datetime and checker/number match again.
    DECLARE erp_update CURSOR LOCAL FAST_FORWARD FOR
    SELECT * FROM (VALUES ('AS_INGCO','INGCO','invoice','AR_Invoices','InvoiceID','InvoiceNumber'),
                          ('AS_INGCO','INGCO','transfer','IC_Mutations','MutationID','MutationNumber'),
                          ('AS_SMI','SMI','invoice','AR_Invoices','InvoiceID','InvoiceNumber'),
                          ('AS_SMI','SMI','transfer','IC_Mutations','MutationID','MutationNumber')) v(DbName,Company,DocType,TableName,IdColumn,NumberColumn);
    OPEN erp_update; FETCH NEXT FROM erp_update INTO @Db,@Company,@Type,@ErpTable,@IdColumn,@NumberColumn;
    WHILE @@FETCH_STATUS=0
    BEGIN
        SELECT @Expected=COUNT_BIG(*) FROM #WcERPReview WHERE Company=@Company AND DocumentType=@Type AND ReviewStatus='MATCH_UTC';
        SET @Qualified=QUOTENAME(@Db)+N'.dbo.'+QUOTENAME(@ErpTable);
        SET @Sql=N'UPDATE e SET CheckedDateTime=DATEADD(hour,7,e.CheckedDateTime) FROM '+@Qualified+N' e JOIN #WcERPReview r ON r.DocumentID=e.'+QUOTENAME(@IdColumn)+N' WHERE r.Company=@company AND r.DocumentType=@type AND r.ReviewStatus=''MATCH_UTC'' AND CONVERT(datetime2(7),e.CheckedDateTime)=r.OldERPTime AND LTRIM(RTRIM(CONVERT(nvarchar(255),e.CheckedBy))) COLLATE DATABASE_DEFAULT=LTRIM(RTRIM(LEFT(r.CheckerName,30))) AND LTRIM(RTRIM(CONVERT(nvarchar(100),e.'+QUOTENAME(@NumberColumn)+N'))) COLLATE DATABASE_DEFAULT=LTRIM(RTRIM(r.DocumentNumber)); SET @n=ROWCOUNT_BIG();';
        EXEC sys.sp_executesql @Sql,N'@company varchar(10),@type varchar(12),@n bigint OUTPUT',@Company,@Type,@Changed OUTPUT;
        IF @Changed<>@Expected THROW 51011,'ERP row count changed during correction; rolling back.',1;
        SELECT @Db AS ERPDatabase,@ErpTable AS ERPTable,@Changed AS UpdatedRows;
        FETCH NEXT FROM erp_update INTO @Db,@Company,@Type,@ErpTable,@IdColumn,@NumberColumn;
    END;
    CLOSE erp_update; DEALLOCATE erp_update;

    -- Update expiry BEFORE generated_at so the original OTP creation time selects it.
    DECLARE app_update CURSOR LOCAL FAST_FORWARD FOR SELECT TableName,ColumnName,FilterColumn FROM #WcColumns ORDER BY TableName,CASE WHEN ColumnName='expires_at' THEN 0 ELSE 1 END,ColumnName;
    OPEN app_update; FETCH NEXT FROM app_update INTO @Table,@Col,@Filter;
    WHILE @@FETCH_STATUS=0
    BEGIN
        SELECT @Expected=CandidateCount FROM #WcSummary WHERE TableName=@Table AND ColumnName=@Col;
        SET @Qualified=N'dbo.'+QUOTENAME(@Table);
        SET @Predicate=QUOTENAME(@Filter)+N'>=@from AND '+QUOTENAME(@Filter)+N'<@until AND '+QUOTENAME(@Col)+N' IS NOT NULL';
        SET @Sql=N'UPDATE '+@Qualified+N' SET '+QUOTENAME(@Col)+N'=DATEADD(hour,7,'+QUOTENAME(@Col)+N') WHERE '+@Predicate+N'; SET @n=ROWCOUNT_BIG();';
        EXEC sys.sp_executesql @Sql,N'@from datetime2(7),@until datetime2(7),@n bigint OUTPUT',@FromUtc,@UntilUtc,@Changed OUTPUT;
        IF @Expected<>@Changed THROW 51012,'AppHub row count changed during correction; rolling back.',1;
        UPDATE #WcSummary SET UpdatedCount=@Changed WHERE TableName=@Table AND ColumnName=@Col;
        FETCH NEXT FROM app_update INTO @Table,@Col,@Filter;
    END;
    CLOSE app_update; DEALLOCATE app_update;

    -- Persistent single-use guard; written in the same transaction as all updates.
    IF OBJECT_ID(@LedgerObject,'U') IS NULL
        EXEC(N'CREATE TABLE dbo.warehousecheck_timezone_correction_log (batch_key nvarchar(100) NOT NULL PRIMARY KEY, old_utc_from datetime2(7) NOT NULL, old_utc_until datetime2(7) NOT NULL, applied_utc datetime2(7) NOT NULL, apphub_values bigint NOT NULL, erp_rows bigint NOT NULL, skipped_erp_rows bigint NOT NULL);');
    DECLARE @AppValues bigint=(SELECT COALESCE(SUM(UpdatedCount),0) FROM #WcSummary),
            @ERPValues bigint=(SELECT COUNT_BIG(*) FROM #WcERPReview WHERE ReviewStatus='MATCH_UTC'),
            @Skipped bigint=(SELECT COUNT_BIG(*) FROM #WcERPReview WHERE ReviewStatus<>'MATCH_UTC');
    EXEC sys.sp_executesql N'INSERT dbo.warehousecheck_timezone_correction_log VALUES (@key,@from,@until,SYSUTCDATETIME(),@app,@erp,@skipped);',N'@key nvarchar(100),@from datetime2(7),@until datetime2(7),@app bigint,@erp bigint,@skipped bigint',@BatchKey,@FromUtc,@UntilUtc,@AppValues,@ERPValues,@Skipped;
    COMMIT TRANSACTION;
    SELECT * FROM #WcSummary ORDER BY TableName,ColumnName;
    SELECT 'COMMITTED - do not run again' AS Result,@AppValues AS AppHubDatetimeValues,@ERPValues AS ERPRecords,@Skipped AS ERPRecordsSkipped;
END TRY
BEGIN CATCH
    IF XACT_STATE()<>0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;

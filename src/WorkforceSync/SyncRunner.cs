using Microsoft.Extensions.Logging;
using WorkforceSync.Data;
using WorkforceSync.Finance;
using WorkforceSync.Sources;

namespace WorkforceSync;

/// <summary>
/// One nightly run: read the cloud HRIS and payroll provider, and the on-premises finance files, stage everything, apply it in one
/// SQL transaction, and record the outcome in the run log whether it worked or not.
/// </summary>
internal sealed partial class SyncRunner(HrisClient hris, PayrollClient payroll, SyncMetrics metrics, FinanceOptions finance, string repoRoot,
    SyncRepository repository, StagingWriter staging, ILogger<SyncRunner> logger)
{
    public async Task<SyncRunSummary> RunAsync(string sourceLabel, CancellationToken cancellationToken)
    {
        var syncRunId = await repository.StartRunAsync(sourceLabel, cancellationToken).ConfigureAwait(false);
        LogStarted(logger, syncRunId, sourceLabel);
        try
        {
            var payload = await ReadAsync(cancellationToken).ConfigureAwait(false);
            LogRead(logger, payload.Employees.Count, payload.Workers.Count, payload.Timesheets.Count, payload.PayRuns.Count, payload.PayLines.Count,
                payload.Ledger.Rows.Count, metrics.PagesFetched, metrics.HttpRetries, metrics.TokenRequests);

            await staging.WriteAsync(syncRunId, payload, cancellationToken).ConfigureAwait(false);
            await repository.ApplyAsync(syncRunId, cancellationToken).ConfigureAwait(false);
            await repository.FinishAsync(syncRunId, "Succeeded", metrics, null, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            // Record the failure with what happened, then let the caller see the original error.
            // CancellationToken.None: a cancelled run must still be written down as failed.
            LogFailed(logger, ex, syncRunId);
            await repository.FinishAsync(syncRunId, "Failed", metrics, $"{ex.GetType().Name}: {ex.Message}", CancellationToken.None)
                .ConfigureAwait(false);
            throw;
        }

        var summary = await repository.GetRunAsync(syncRunId, cancellationToken).ConfigureAwait(false);
        LogFinished(logger, syncRunId, summary.RowsInserted ?? 0, summary.RowsUpdated ?? 0, summary.RowsRejected ?? 0);
        return summary;
    }

    private async Task<SyncPayload> ReadAsync(CancellationToken cancellationToken)
    {
        var employees = await ToListAsync(hris.GetEmployeesAsync(cancellationToken)).ConfigureAwait(false);
        var workers = await ToListAsync(payroll.GetWorkersAsync(cancellationToken)).ConfigureAwait(false);
        var timecards = await ToListAsync(payroll.GetTimecardsAsync(cancellationToken)).ConfigureAwait(false);
        var payRuns = await ToListAsync(payroll.GetPayRunsAsync(cancellationToken)).ConfigureAwait(false);
        var payLines = new List<PayrollLine>();
        foreach (var run in payRuns.Where(r => !string.IsNullOrWhiteSpace(r.PayRunId)))
        {
            payLines.AddRange(await ToListAsync(payroll.GetPayLinesAsync(run.PayRunId!, cancellationToken)).ConfigureAwait(false));
        }

        var folder = Path.GetFullPath(Path.Combine(repoRoot, finance.Folder));
        var ledger = await CsvReader.ReadFileAsync(Path.Combine(folder, finance.LedgerFile), cancellationToken).ConfigureAwait(false);
        var costCenters = await CsvReader.ReadFileAsync(Path.Combine(folder, finance.CostCenterFile), cancellationToken).ConfigureAwait(false);
        var budget = await CsvReader.ReadFileAsync(Path.Combine(folder, finance.PositionBudgetFile), cancellationToken).ConfigureAwait(false);
        return new SyncPayload(employees, workers, timecards, payRuns, payLines, ledger, costCenters, budget);
    }

    private static async Task<List<T>> ToListAsync<T>(IAsyncEnumerable<T> items)
    {
        var list = new List<T>();
        await foreach (var item in items.ConfigureAwait(false))
        {
            list.Add(item);
        }
        return list;
    }

    [LoggerMessage(Level = LogLevel.Information, Message = "Sync run {SyncRunId} started ({SourceLabel}).")]
    private static partial void LogStarted(ILogger logger, int syncRunId, string sourceLabel);

    [LoggerMessage(Level = LogLevel.Information, Message = "Read {Employees} HRIS employees, {Workers} payroll workers, {Timesheets} timecards, {PayRuns} pay runs, {PayLines} pay lines, {LedgerLines} ledger lines. Pages {Pages}, HTTP retries {Retries}, token requests {Tokens}.")]
    private static partial void LogRead(ILogger logger, int employees, int workers, int timesheets, int payRuns, int payLines, int ledgerLines,
        int pages, int retries, int tokens);

    [LoggerMessage(Level = LogLevel.Information, Message = "Sync run {SyncRunId} succeeded: {Inserted} inserted, {Updated} updated, {Rejected} rejected.")]
    private static partial void LogFinished(ILogger logger, int syncRunId, int inserted, int updated, int rejected);

    [LoggerMessage(Level = LogLevel.Error, Message = "Sync run {SyncRunId} failed. The SQL transaction rolled back; the run log has the reason.")]
    private static partial void LogFailed(ILogger logger, Exception exception, int syncRunId);
}

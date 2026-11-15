using System.Data;
using System.Globalization;
using Microsoft.Data.SqlClient;
using WorkforceSync.Finance;
using WorkforceSync.Sources;

namespace WorkforceSync.Data;

/// <summary>Everything one sync read, before SQL judges any of it.</summary>
internal sealed record SyncPayload(
    IReadOnlyList<HrisEmployee> Employees,
    IReadOnlyList<PayrollWorker> Workers,
    IReadOnlyList<PayrollTimecard> Timesheets,
    IReadOnlyList<PayrollRun> PayRuns,
    IReadOnlyList<PayrollLine> PayLines,
    CsvTable Ledger,
    CsvTable CostCenters,
    CsvTable PositionBudget)
{
    public int RowCount => Employees.Count + Workers.Count + Timesheets.Count + PayRuns.Count + PayLines.Count
                           + Ledger.Rows.Count + CostCenters.Rows.Count + PositionBudget.Rows.Count;
}

/// <summary>
/// Bulk-copies a payload into the stg tables, every value as invariant text, tagged with the sync run.
/// SqlBulkCopy is the right tool: thousands of rows in one round trip, and staging has no triggers or constraints to fire.
/// </summary>
internal sealed class StagingWriter(string connectionString)
{
    public async Task WriteAsync(int syncRunId, SyncPayload payload, CancellationToken cancellationToken)
    {
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken).ConfigureAwait(false);

        await CopyAsync(connection, "stg.employee", syncRunId,
            ["employee_id", "first_name", "last_name", "position_id", "job_title", "cost_center", "pay_type", "pay_rate",
             "hire_date", "termination_date", "status", "updated_at"],
            payload.Employees.Select(e => new[] { e.EmployeeId, e.FirstName, e.LastName, e.PositionId, e.JobTitle, e.CostCenter,
                                                  e.PayType, Text(e.PayRate), e.HireDate, e.TerminationDate, e.Status, e.UpdatedAt }),
            cancellationToken).ConfigureAwait(false);

        await CopyAsync(connection, "stg.payroll_worker", syncRunId,
            ["worker_id", "employee_number", "first_name", "last_name", "pay_type", "pay_rate", "home_cost_center",
             "hire_date", "termination_date", "status"],
            payload.Workers.Select(w => new[] { w.WorkerId, w.EmployeeNumber, w.FirstName, w.LastName, w.PayType, Text(w.PayRate),
                                                w.HomeCostCenter, w.HireDate, w.TerminationDate, w.Status }),
            cancellationToken).ConfigureAwait(false);

        await CopyAsync(connection, "stg.timesheet", syncRunId,
            ["timesheet_id", "worker_id", "week_ending", "cost_center", "regular_hours", "overtime_hours", "approved"],
            payload.Timesheets.Select(t => new[] { t.TimesheetId, t.WorkerId, t.WeekEnding, t.CostCenter, Text(t.RegularHours),
                                                   Text(t.OvertimeHours), t.Approved is null ? null : t.Approved.Value ? "1" : "0" }),
            cancellationToken).ConfigureAwait(false);

        await CopyAsync(connection, "stg.pay_run", syncRunId,
            ["pay_run_id", "period_start", "period_end", "pay_date", "status"],
            payload.PayRuns.Select(r => new[] { r.PayRunId, r.PeriodStart, r.PeriodEnd, r.PayDate, r.Status }),
            cancellationToken).ConfigureAwait(false);

        await CopyAsync(connection, "stg.pay_line", syncRunId,
            ["pay_line_id", "pay_run_id", "worker_id", "cost_center", "earning_code", "hours", "amount"],
            payload.PayLines.Select(l => new[] { l.PayLineId, l.PayRunId, l.WorkerId, l.CostCenter, l.EarningCode, Text(l.Hours), Text(l.Amount) }),
            cancellationToken).ConfigureAwait(false);

        await CopyCsvAsync(connection, "stg.gl_line", syncRunId, payload.Ledger, LedgerColumns, cancellationToken).ConfigureAwait(false);
        await CopyCsvAsync(connection, "stg.cost_center", syncRunId, payload.CostCenters, CostCenterColumns, cancellationToken).ConfigureAwait(false);
        await CopyCsvAsync(connection, "stg.position_budget", syncRunId, payload.PositionBudget, PositionBudgetColumns, cancellationToken).ConfigureAwait(false);
    }

    // The columns each finance file must carry. Extra columns are ignored; a missing one stops the run with its name.
    public static readonly string[] LedgerColumns =
        ["journal_id", "line_no", "posting_date", "account", "cost_center", "amount", "source", "source_ref", "memo"];

    public static readonly string[] CostCenterColumns =
        ["cost_center", "dept_code", "dept_name", "site_code", "site_name", "allocation_role"];

    public static readonly string[] PositionBudgetColumns =
        ["position_id", "cost_center", "job_title", "pay_type", "budgeted_fte", "budgeted_rate", "effective_from", "effective_to"];

    private static string? Text(decimal? value) => value?.ToString(CultureInfo.InvariantCulture);

    private static Task CopyCsvAsync(SqlConnection connection, string table, int syncRunId, CsvTable csv, string[] columns,
        CancellationToken cancellationToken)
    {
        csv.RequireColumns(columns);
        return CopyAsync(connection, table, syncRunId, columns,
            csv.Rows.Select(row => columns.Select(c => (string?)row[c]).ToArray()), cancellationToken);
    }

    private static async Task CopyAsync(SqlConnection connection, string table, int syncRunId, string[] columns,
        IEnumerable<string?[]> rows, CancellationToken cancellationToken)
    {
        using var data = new DataTable(table) { Locale = CultureInfo.InvariantCulture };
        data.Columns.Add("sync_run_id", typeof(int));
        foreach (var column in columns)
        {
            data.Columns.Add(column, typeof(string));
        }
        foreach (var values in rows)
        {
            var row = data.NewRow();
            row[0] = syncRunId;
            for (var i = 0; i < columns.Length; i++)
            {
                row[i + 1] = (object?)values[i] ?? DBNull.Value;
            }
            data.Rows.Add(row);
        }

        using var bulk = new SqlBulkCopy(connection) { DestinationTableName = table, BatchSize = 5000, BulkCopyTimeout = 300 };
        foreach (DataColumn column in data.Columns)
        {
            bulk.ColumnMappings.Add(column.ColumnName, column.ColumnName);
        }
        await bulk.WriteToServerAsync(data, cancellationToken).ConfigureAwait(false);
    }
}

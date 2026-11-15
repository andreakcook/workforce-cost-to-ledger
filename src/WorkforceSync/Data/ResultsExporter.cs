using System.Text.Encodings.Web;
using System.Text.Json;
using Microsoft.Data.SqlClient;

namespace WorkforceSync.Data;

/// <summary>
/// Reads the wf and recon views and writes view/results.json plus view/results.js (the same data as a script,
/// so the page opens from disk or GitHub Pages with no server). Every figure on the page comes from here.
/// </summary>
internal static class ResultsExporter
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    private static readonly Dictionary<string, string> Queries = new(StringComparer.Ordinal)
    {
        ["summary"] = """
            SELECT pay_runs = COUNT(*), first_pay_date = MIN(pay_date), last_pay_date = MAX(pay_date),
                   payroll_total = SUM(payroll_total), ledger_total = SUM(ledger_total),
                   segments = SUM(segments), segments_matched = SUM(segments_matched),
                   runs_fully_matched = SUM(CASE WHEN segments = segments_matched THEN 1 ELSE 0 END)
            FROM recon.v_agreed_totals
            """,
        ["agreedTotals"] = "SELECT pay_run_id, pay_date, payroll_total, ledger_total, variance, segments, segments_matched FROM recon.v_agreed_totals ORDER BY pay_date",
        ["laborCostByDeptSite"] = """
            SELECT dept_code, dept_name, site_code, site_name,
                   hours = SUM(hours), overtime_hours = SUM(overtime_hours), wages = SUM(wages),
                   overtime_wages = SUM(overtime_wages), loaded_cost = SUM(loaded_cost),
                   allocated_cost = SUM(CASE WHEN basis = 'ALLOCATED' THEN loaded_cost ELSE 0 END)
            FROM wf.v_labor_cost
            GROUP BY dept_code, dept_name, site_code, site_name
            ORDER BY dept_code, site_code
            """,
        ["laborCostByMonth"] = """
            SELECT pay_month, dept_code, loaded_cost = SUM(loaded_cost), wages = SUM(wages + overtime_wages)
            FROM wf.v_labor_cost GROUP BY pay_month, dept_code ORDER BY pay_month, dept_code
            """,
        ["overtimeByRun"] = """
            SELECT pay_run_id, pay_date,
                   overtime_hours = SUM(overtime_hours), hourly_hours = SUM(hourly_hours), overtime_wages = SUM(overtime_wages),
                   spotlight_overtime_hours = SUM(CASE WHEN cost_center = s.spotlight THEN overtime_hours ELSE 0 END),
                   spotlight_cost_center = MAX(s.spotlight)
            FROM wf.v_overtime_trend
            CROSS JOIN (SELECT TOP (1) spotlight = cost_center FROM wf.v_overtime_trend
                        GROUP BY cost_center ORDER BY SUM(overtime_hours) DESC) AS s
            GROUP BY pay_run_id, pay_date ORDER BY pay_date
            """,
        ["vacancyByRun"] = """
            SELECT as_of, budgeted_positions = SUM(budgeted_positions), vacant_positions = SUM(vacant_positions),
                   vacancy_rate = CAST(SUM(vacant_positions) AS DECIMAL(9, 4)) / NULLIF(SUM(budgeted_positions), 0)
            FROM wf.v_vacancy GROUP BY as_of ORDER BY as_of
            """,
        ["openPositions"] = """
            SELECT v.cost_center, v.dept_code, v.site_code, v.vacant_positions, v.vacant_fte
            FROM wf.v_vacancy AS v
            WHERE v.as_of = (SELECT MAX(as_of) FROM wf.v_vacancy) AND v.vacant_positions > 0
            ORDER BY v.vacant_positions DESC, v.cost_center
            """,
        ["utilizationByDept"] = """
            SELECT u.dept_code, cc.dept_name, paid_hours = SUM(u.paid_hours), budgeted_hours = SUM(u.budgeted_hours),
                   utilization = SUM(u.paid_hours) / NULLIF(SUM(u.budgeted_hours), 0)
            FROM wf.v_utilization AS u
            JOIN ref.cost_center AS cc ON cc.cost_center = u.cost_center
            GROUP BY u.dept_code, cc.dept_name ORDER BY u.dept_code
            """,
        ["spotlightStory"] = """
            SELECT TOP (1) v.cost_center, cc.dept_name, cc.site_name,
                   first_open = MIN(CASE WHEN vacant_positions > 0 THEN as_of END),
                   last_open  = MAX(CASE WHEN vacant_positions > 0 THEN as_of END),
                   most_open  = MAX(vacant_positions)
            FROM wf.v_vacancy AS v
            JOIN ref.cost_center AS cc ON cc.cost_center = v.cost_center
            WHERE v.cost_center = (SELECT TOP (1) cost_center FROM wf.v_overtime_trend GROUP BY cost_center ORDER BY SUM(overtime_hours) DESC)
            GROUP BY v.cost_center, cc.dept_name, cc.site_name
            """,
        ["peopleInStep"] = """
            SELECT hris_active   = (SELECT COUNT(*) FROM core.employee WHERE termination_date IS NULL),
                   payroll_active = (SELECT COUNT(*) FROM core.payroll_worker WHERE termination_date IS NULL),
                   matched       = (SELECT COUNT(*) FROM core.employee AS e
                                    JOIN core.payroll_worker AS w ON w.employee_number = e.employee_id
                                    WHERE e.termination_date IS NULL AND w.termination_date IS NULL),
                   same_rate     = (SELECT COUNT(*) FROM core.employee AS e
                                    JOIN core.payroll_worker AS w ON w.employee_number = e.employee_id
                                    WHERE e.termination_date IS NULL AND w.termination_date IS NULL AND e.pay_rate = w.pay_rate)
            """,
        ["staffingForecast"] = """
            SELECT cost_center, dept_name, site_name, method, avg_paid_hours, fte_at_pace, budgeted_fte, fte_gap
            FROM wf.v_staffing_forecast ORDER BY ABS(fte_gap) DESC, cost_center
            """,
        ["exceptions"] = """
            SELECT exception_type, owner_role, next_step, pay_run_id, cost_center, record_key,
                   payroll_amount, ledger_amount, variance, hours, detail
            FROM recon.v_open_exceptions ORDER BY sort_order, pay_run_id, cost_center
            """,
        ["syncRuns"] = """
            SELECT TOP (5) sync_run_id, status, started_at, finished_at, pages_fetched, http_retries, token_requests,
                   rows_staged, rows_inserted, rows_updated, rows_rejected
            FROM etl.sync_run ORDER BY sync_run_id DESC
            """,
        ["syncSteps"] = """
            SELECT step_name, rows_staged, rows_inserted, rows_updated, rows_rejected
            FROM etl.sync_step
            WHERE sync_run_id = (SELECT MAX(sync_run_id) FROM etl.sync_run WHERE status = 'Succeeded')
            ORDER BY sync_step_id
            """,
        ["opsJobs"] = """
            SELECT job_name, started_at, finished_at, outcome, detail
            FROM (SELECT *, rn = ROW_NUMBER() OVER (PARTITION BY job_name ORDER BY job_history_id DESC) FROM ops.job_history) AS j
            WHERE rn = 1 ORDER BY job_name
            """,
    };

    public static async Task<string> ExportAsync(string connectionString, string outFolder, IReadOnlyDictionary<string, string> labels,
        CancellationToken cancellationToken)
    {
        var result = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["generatedAt"] = DateTimeOffset.UtcNow.ToString("yyyy-MM-dd HH:mm 'UTC'", System.Globalization.CultureInfo.InvariantCulture),
            ["labels"] = labels,
        };
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken).ConfigureAwait(false);
        foreach (var (name, sql) in Queries)
        {
            result[name] = await ReadAsync(connection, sql, cancellationToken).ConfigureAwait(false);
        }

        Directory.CreateDirectory(outFolder);
        var json = JsonSerializer.Serialize(result, JsonOptions);
        await File.WriteAllTextAsync(Path.Combine(outFolder, "results.json"), json + "\n", cancellationToken).ConfigureAwait(false);
        // UnsafeRelaxedJsonEscaping still escapes '<', so the data cannot close the script tag.
        await File.WriteAllTextAsync(Path.Combine(outFolder, "results.js"), $"window.WORKFORCE_RESULTS = {json};\n", cancellationToken)
            .ConfigureAwait(false);
        return outFolder;
    }

    private static async Task<List<Dictionary<string, object?>>> ReadAsync(SqlConnection connection, string sql, CancellationToken cancellationToken)
    {
        await using var command = new SqlCommand(sql, connection) { CommandTimeout = 120 };
        await using var reader = await command.ExecuteReaderAsync(cancellationToken).ConfigureAwait(false);
        var rows = new List<Dictionary<string, object?>>();
        while (await reader.ReadAsync(cancellationToken).ConfigureAwait(false))
        {
            var row = new Dictionary<string, object?>(StringComparer.Ordinal);
            for (var i = 0; i < reader.FieldCount; i++)
            {
                var value = reader.IsDBNull(i) ? null : reader.GetValue(i);
                row[reader.GetName(i)] = value switch
                {
                    DateTime d => d.ToString(d.TimeOfDay == TimeSpan.Zero ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm", System.Globalization.CultureInfo.InvariantCulture),
                    _ => value,
                };
            }
            rows.Add(row);
        }
        return rows;
    }
}

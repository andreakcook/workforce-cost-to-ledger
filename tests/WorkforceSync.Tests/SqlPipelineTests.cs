using System.Globalization;
using System.Text.Json;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging.Abstractions;
using WorkforceSync.Data;
using WorkforceSync.Finance;
using WorkforceSync.Sources;

namespace WorkforceSync.Tests;

/// <summary>
/// The whole path against a real SQL Server: mock HRIS (with injected 503s, 429s and token expiry) and the finance
/// files, through staging and the stored procedures, into allocation and reconciliation. Every expected figure
/// comes from data/expected.json, which the generator computes independently of the SQL.
/// </summary>
public sealed class SqlPipelineFixture : IAsyncLifetime
{
    public string ConnectionString { get; private set; } = string.Empty;

    internal SyncRunSummary FirstRun { get; private set; } = null!;

    internal SyncRunSummary SecondRun { get; private set; } = null!;

    public static bool Enabled => LoadEnv() && !string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("WF_TEST_SQL"));

    private static bool LoadEnv()
    {
        DotEnv.Load(Repo.Path(".env"));
        return true;
    }

    internal static async Task<string> NewDatabaseAsync()
    {
        var builder = new SqlConnectionStringBuilder(Environment.GetEnvironmentVariable("WF_TEST_SQL"))
        {
            InitialCatalog = $"WorkforceCost_Test_{Guid.NewGuid():N}"[..28],
        };
        await DatabaseDeployer.DeployAsync(builder.ConnectionString, Repo.Path("sql"), CancellationToken.None);
        return builder.ConnectionString;
    }

    internal static async Task<SyncRunSummary> SyncAsync(string connectionString, MockSystemsHost host)
    {
        var metrics = new SyncMetrics();
        var (hris, hrisLifetime) = ApiClientFactory.Create(MockSystemsHost.HrisOptions(pageSize: 200), metrics, () => host.Server.CreateHandler());
        var (payroll, payrollLifetime) = ApiClientFactory.Create(MockSystemsHost.PayrollOptions(pageSize: 200), metrics, () => host.Server.CreateHandler());
        using (hrisLifetime)
        using (payrollLifetime)
        {
            var runner = new SyncRunner(new HrisClient(hris), new PayrollClient(payroll), metrics, new FinanceOptions(), Repo.Root, new SyncRepository(connectionString),
                new StagingWriter(connectionString), NullLogger<SyncRunner>.Instance);
            return await runner.RunAsync("test: in-memory mock HRIS and payroll provider + sample finance files", CancellationToken.None);
        }
    }

    public async Task InitializeAsync()
    {
        if (!Enabled)
        {
            return;
        }
        ConnectionString = await NewDatabaseAsync();
        // Deploying twice must be safe: that is how upgrades ship.
        await DatabaseDeployer.DeployAsync(ConnectionString, Repo.Path("sql"), CancellationToken.None);
        await using var host = new MockSystemsHost(new()
        {
            ["MockSystems:FailEveryNthRequest"] = "7",
            ["MockSystems:RateLimitEveryNthRequest"] = "11",
            ["MockSystems:TokenMaxUses"] = "25",
        });
        FirstRun = await SyncAsync(ConnectionString, host);
        SecondRun = await SyncAsync(ConnectionString, host);
    }

    public async Task DisposeAsync()
    {
        if (Enabled && ConnectionString.Length > 0)
        {
            await DatabaseDeployer.DropAsync(ConnectionString, CancellationToken.None);
        }
    }
}

public class SqlPipelineTests(SqlPipelineFixture fixture) : IClassFixture<SqlPipelineFixture>
{
    private static readonly JsonElement Expected =
        JsonDocument.Parse(File.ReadAllText(Repo.Path("data", "expected.json"))).RootElement;

    private static decimal Money(JsonElement element) => decimal.Parse(element.GetString()!, CultureInfo.InvariantCulture);

    private async Task<T> ScalarAsync<T>(string sql)
    {
        await using var connection = new SqlConnection(fixture.ConnectionString);
        await connection.OpenAsync();
        await using var command = new SqlCommand(sql, connection);
        return (T)Convert.ChangeType((await command.ExecuteScalarAsync())!, typeof(T), CultureInfo.InvariantCulture);
    }

    private async Task<List<string>> ColumnAsync(string sql)
    {
        await using var connection = new SqlConnection(fixture.ConnectionString);
        await connection.OpenAsync();
        await using var command = new SqlCommand(sql, connection);
        await using var reader = await command.ExecuteReaderAsync();
        var values = new List<string>();
        while (await reader.ReadAsync())
        {
            values.Add(Convert.ToString(reader.GetValue(0), CultureInfo.InvariantCulture)!);
        }
        return values;
    }

    [SqlFact]
    public async Task First_run_loads_every_source_and_logs_how_hard_it_worked()
    {
        var counts = Expected.GetProperty("counts");
        Assert.Equal("Succeeded", fixture.FirstRun.Status);
        Assert.True(fixture.FirstRun.HttpRetries > 0, "the fault injector should have forced retries");
        Assert.True(fixture.FirstRun.TokenRequests > 1, "tokens should have been refreshed mid-run");
        Assert.Equal(counts.GetProperty("employees").GetInt32(), await ScalarAsync<int>("SELECT COUNT(*) FROM core.employee"));
        Assert.Equal(counts.GetProperty("workers").GetInt32(), await ScalarAsync<int>("SELECT COUNT(*) FROM core.payroll_worker"));
        Assert.Equal(counts.GetProperty("timesheets").GetInt32() - 1, await ScalarAsync<int>("SELECT COUNT(*) FROM core.timesheet"));
        Assert.Equal(counts.GetProperty("payLines").GetInt32(), await ScalarAsync<int>("SELECT COUNT(*) FROM core.pay_line"));
        Assert.Equal(counts.GetProperty("budgetedPositions").GetInt32(), await ScalarAsync<int>("SELECT COUNT(*) FROM ref.position_budget"));
        Assert.Equal(0, await ScalarAsync<int>("SELECT COUNT(*) FROM stg.pay_line"));
    }

    [SqlFact]
    public void Running_the_same_sync_again_changes_nothing()
    {
        Assert.Equal("Succeeded", fixture.SecondRun.Status);
        Assert.Equal(0, fixture.SecondRun.RowsInserted);
        Assert.Equal(0, fixture.SecondRun.RowsUpdated);
        Assert.Equal(1, fixture.SecondRun.RowsRejected);   // the bad timesheet is still in the source, and still refused
    }

    [SqlFact]
    public async Task Allocated_labor_ties_to_payroll_to_the_cent()
    {
        var payroll = await ScalarAsync<decimal>("SELECT SUM(amount) FROM core.pay_line");
        var allocated = await ScalarAsync<decimal>("SELECT SUM(wages + overtime_wages) FROM alloc.labor_cost");
        var runsOff = await ScalarAsync<int>(
            """
            SELECT COUNT(*) FROM (
                SELECT pay_run_id, s = SUM(amount) FROM core.pay_line GROUP BY pay_run_id) AS p
            JOIN (SELECT pay_run_id, s = SUM(wages + overtime_wages) FROM alloc.labor_cost GROUP BY pay_run_id) AS a
              ON a.pay_run_id = p.pay_run_id
            WHERE a.s <> p.s
            """);

        Assert.Equal(Money(Expected.GetProperty("totalPayroll")), payroll);
        Assert.Equal(payroll, allocated);
        Assert.Equal(0, runsOff);
    }

    [SqlFact]
    public async Task Site_administration_is_spread_across_that_sites_departments_exactly()
    {
        var unspread = await ScalarAsync<int>("SELECT COUNT(*) FROM alloc.labor_cost WHERE dept_code = 'ADM'");
        var poolsOff = await ScalarAsync<int>(
            """
            SELECT COUNT(*) FROM (
                SELECT pl.pay_run_id, cc.site_code, s = SUM(pl.amount)
                FROM core.pay_line AS pl JOIN ref.cost_center AS cc ON cc.cost_center = pl.cost_center
                WHERE cc.allocation_role = 'SHARED' GROUP BY pl.pay_run_id, cc.site_code) AS p
            JOIN (SELECT pay_run_id, site_code, s = SUM(wages + overtime_wages)
                  FROM alloc.labor_cost WHERE basis = 'ALLOCATED' GROUP BY pay_run_id, site_code) AS a
              ON a.pay_run_id = p.pay_run_id AND a.site_code = p.site_code
            WHERE a.s <> p.s
            """);

        Assert.Equal(0, unspread);
        Assert.Equal(0, poolsOff);
    }

    [SqlFact]
    public async Task Reconciliation_finds_the_planted_ledger_variance_and_nothing_else()
    {
        var variance = Expected.GetProperty("variance");
        var rows = await ColumnAsync(
            """
            SELECT CONCAT(exception_type, '|', pay_run_id, '|', cost_center, '|', variance)
            FROM recon.v_open_exceptions
            WHERE exception_type IN ('PAYROLL_LEDGER_VARIANCE', 'PAYROLL_ONLY', 'LEDGER_ONLY')
            """);

        var expected = $"PAYROLL_LEDGER_VARIANCE|{variance.GetProperty("payRunId").GetString()}|{variance.GetProperty("costCenter").GetString()}|{variance.GetProperty("payrollMinusLedger").GetString()}";
        Assert.Equal([expected], rows);
    }

    [SqlFact]
    public async Task The_unmapped_cost_center_is_raised_with_every_dollar_waiting_on_it()
    {
        var unmapped = Expected.GetProperty("unmappedCostCenter");
        var rows = await ColumnAsync(
            "SELECT CONCAT(cost_center, '|', payroll_amount) FROM recon.v_open_exceptions WHERE exception_type = 'UNMAPPED_COST_CENTER'");
        var allocatedUnmapped = await ScalarAsync<decimal>("SELECT SUM(wages + overtime_wages) FROM alloc.labor_cost WHERE basis = 'UNMAPPED'");

        Assert.Equal([$"{unmapped.GetProperty("costCenter").GetString()}|{unmapped.GetProperty("amount").GetString()}"], rows);
        Assert.Equal(Money(unmapped.GetProperty("amount")), allocatedUnmapped);
    }

    [SqlFact]
    public async Task The_hris_accuracy_check_finds_time_paid_after_a_termination()
    {
        var expected = Expected.GetProperty("paidAfterTermination").EnumerateArray().Select(e => e.GetProperty("timesheetId").GetString()!).ToList();
        var rows = await ColumnAsync("SELECT record_key FROM recon.v_open_exceptions WHERE exception_type = 'PAID_AFTER_TERMINATION'");

        Assert.Equal(expected, rows);
    }

    [SqlFact]
    public async Task Overtime_spikes_match_the_independent_calculation()
    {
        var expected = Expected.GetProperty("overtimeSpikes").EnumerateArray()
            .Select(e => $"{e.GetProperty("payRunId").GetString()}|{e.GetProperty("costCenter").GetString()}|{e.GetProperty("overtimeHours").GetString()}")
            .Order(StringComparer.Ordinal).ToList();
        var rows = await ColumnAsync(
            "SELECT CONCAT(pay_run_id, '|', cost_center, '|', hours) FROM recon.v_open_exceptions WHERE exception_type = 'OVERTIME_SPIKE' ORDER BY 1");

        Assert.Equal(expected, rows);
    }

    [SqlFact]
    public async Task A_bad_timesheet_is_refused_with_a_reason_and_kept_for_the_owner()
    {
        var expected = Expected.GetProperty("rejectedTimesheets")[0].GetString();
        var reasons = await ColumnAsync(
            $"SELECT CONCAT(source_key, '|', reason) FROM etl.rejected_row WHERE sync_run_id = {fixture.FirstRun.SyncRunId}");
        var exceptions = await ColumnAsync("SELECT record_key FROM recon.v_open_exceptions WHERE exception_type = 'REJECTED_ROW'");

        Assert.Equal([$"{expected}|BAD_HOURS"], reasons);
        Assert.Equal([expected!], exceptions);
    }

    [SqlFact]
    public async Task Hris_and_payroll_gaps_are_each_found_once()
    {
        var matching = Expected.GetProperty("hrisPayrollMatching");
        var hrisOnly = await ColumnAsync("SELECT record_key FROM recon.v_open_exceptions WHERE exception_type = 'IN_HRIS_NOT_PAYROLL'");
        var payrollOnly = await ColumnAsync("SELECT record_key FROM recon.v_open_exceptions WHERE exception_type = 'IN_PAYROLL_NOT_HRIS'");
        var rates = await ColumnAsync("SELECT CONCAT(record_key, '|', variance) FROM recon.v_open_exceptions WHERE exception_type = 'RATE_MISMATCH'");

        Assert.Equal(matching.GetProperty("inHrisNotPayroll").EnumerateArray().Select(e => e.GetString()!), hrisOnly);
        Assert.Equal(matching.GetProperty("inPayrollNotHris").EnumerateArray().Select(e => e.GetString()!), payrollOnly);
        var rate = matching.GetProperty("rateMismatch")[0];
        var difference = Money(rate.GetProperty("hrisRate")) - Money(rate.GetProperty("payrollRate"));
        Assert.Equal([$"{rate.GetProperty("employeeId").GetString()} / {rate.GetProperty("workerId").GetString()}|{difference.ToString("0.00", CultureInfo.InvariantCulture)}"], rates);
    }

    [SqlFact]
    public async Task Vacancy_shows_the_north_service_seats_open_until_july_and_filled_after()
    {
        var before = await ScalarAsync<int>("SELECT vacant_positions FROM wf.v_vacancy WHERE cost_center = 'SVC-NOR' AND as_of = '2026-07-18'");
        var after = await ScalarAsync<int>("SELECT vacant_positions FROM wf.v_vacancy WHERE cost_center = 'SVC-NOR' AND as_of = '2026-08-01'");

        Assert.Equal(3, before);
        Assert.Equal(0, after);
    }

    [SqlFact]
    public async Task The_staffing_forecast_says_what_method_it_uses()
    {
        var methods = await ColumnAsync("SELECT DISTINCT method FROM wf.v_staffing_forecast");

        var method = Assert.Single(methods);
        Assert.Contains("Not a prediction model", method, StringComparison.Ordinal);
    }

    [SqlFact]
    public async Task A_failure_rolls_back_the_whole_run_and_the_next_run_applies_the_change()
    {
        var connectionString = await SqlPipelineFixture.NewDatabaseAsync();
        var data = Directory.CreateTempSubdirectory("wf-hris-");
        try
        {
            foreach (var system in new[] { "hris", "payroll" })
            {
                Directory.CreateDirectory(Path.Combine(data.FullName, system));
                foreach (var file in Directory.GetFiles(Repo.Path("data", system)))
                {
                    File.Copy(file, Path.Combine(data.FullName, system, Path.GetFileName(file)));
                }
            }
            await using (var host = new MockSystemsHost(new() { ["MockSystems:DataDirectory"] = data.FullName }))
            {
                await SqlPipelineFixture.SyncAsync(connectionString, host);
            }

            // HR gives one employee a raise in the HRIS.
            var path = Path.Combine(data.FullName, "hris", "employees.json");
            var json = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(path))!.AsArray();
            Assert.Equal("E1001", json[0]!["employeeId"]!.GetValue<string>());
            json[0]!["payRate"] = 60000.0;
            File.WriteAllText(path, json.ToJsonString());

            // Something fails late in the run, after the employee upsert has already happened inside the transaction.
            await ExecAsync(connectionString,
                "CREATE TRIGGER alloc.tr_fail_for_test ON alloc.labor_cost AFTER INSERT AS THROW 50999, 'Simulated failure for the rollback test.', 1;");
            await using (var host = new MockSystemsHost(new() { ["MockSystems:DataDirectory"] = data.FullName }))
            {
                await Assert.ThrowsAsync<SqlException>(() => SqlPipelineFixture.SyncAsync(connectionString, host));
            }
            Assert.Equal(52000m, await ScalarOnAsync<decimal>(connectionString, "SELECT pay_rate FROM core.employee WHERE employee_id = 'E1001'"));
            Assert.Equal("Failed", await ScalarOnAsync<string>(connectionString, "SELECT TOP (1) status FROM etl.sync_run ORDER BY sync_run_id DESC"));
            Assert.Contains("Simulated failure", await ScalarOnAsync<string>(connectionString, "SELECT TOP (1) message FROM etl.sync_run ORDER BY sync_run_id DESC"),
                StringComparison.Ordinal);

            // Fixed, run again: exactly one update, and the audit trail records it.
            await ExecAsync(connectionString, "DROP TRIGGER alloc.tr_fail_for_test;");
            SyncRunSummary rerun;
            await using (var host = new MockSystemsHost(new() { ["MockSystems:DataDirectory"] = data.FullName }))
            {
                rerun = await SqlPipelineFixture.SyncAsync(connectionString, host);
            }
            Assert.Equal(0, rerun.RowsInserted);
            Assert.Equal(1, rerun.RowsUpdated);
            Assert.Equal(60000m, await ScalarOnAsync<decimal>(connectionString, "SELECT pay_rate FROM core.employee WHERE employee_id = 'E1001'"));
            Assert.Equal(1, await ScalarOnAsync<int>(connectionString, "SELECT COUNT(*) FROM audit.employee_change WHERE employee_id = 'E1001'"));
        }
        finally
        {
            data.Delete(recursive: true);
            await DatabaseDeployer.DropAsync(connectionString, CancellationToken.None);
        }
    }

    private static async Task ExecAsync(string connectionString, string sql)
    {
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync();
        await using var command = new SqlCommand(sql, connection);
        await command.ExecuteNonQueryAsync();
    }

    private static async Task<T> ScalarOnAsync<T>(string connectionString, string sql)
    {
        await using var connection = new SqlConnection(connectionString);
        await connection.OpenAsync();
        await using var command = new SqlCommand(sql, connection);
        return (T)Convert.ChangeType((await command.ExecuteScalarAsync())!, typeof(T), CultureInfo.InvariantCulture);
    }
}

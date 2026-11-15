using System.Text.Json;
using WorkforceSync.Sources;

namespace WorkforceSync.Tests;

/// <summary>The real clients against the real mock HRIS and payroll provider, hosted in memory. No SQL needed.</summary>
public class MockSystemsApiTests
{
    private static async Task<List<T>> All<T>(IAsyncEnumerable<T> items)
    {
        var list = new List<T>();
        await foreach (var item in items)
        {
            list.Add(item);
        }
        return list;
    }

    private static JsonElement Counts() =>
        JsonDocument.Parse(File.ReadAllText(Repo.Path("data", "expected.json"))).RootElement.GetProperty("counts");

    private static (PayrollClient Client, IDisposable Lifetime) Payroll(MockSystemsHost host, SyncMetrics metrics, int pageSize = 100, string? secret = null)
    {
        var (api, lifetime) = ApiClientFactory.Create(MockSystemsHost.PayrollOptions(secret, pageSize), metrics, () => host.Server.CreateHandler());
        return (new PayrollClient(api), lifetime);
    }

    [Fact]
    public async Task Every_page_of_both_systems_comes_back_each_with_its_own_token()
    {
        await using var host = new MockSystemsHost();
        var metrics = new SyncMetrics();
        var (hrisApi, hrisLifetime) = ApiClientFactory.Create(MockSystemsHost.HrisOptions(pageSize: 50), metrics, () => host.Server.CreateHandler());
        var (payroll, payrollLifetime) = Payroll(host, metrics, pageSize: 250);
        using (hrisLifetime)
        using (payrollLifetime)
        {
            var employees = await All(new HrisClient(hrisApi).GetEmployeesAsync(CancellationToken.None));
            var workers = await All(payroll.GetWorkersAsync(CancellationToken.None));
            var timecards = await All(payroll.GetTimecardsAsync(CancellationToken.None));
            var payRuns = await All(payroll.GetPayRunsAsync(CancellationToken.None));

            var counts = Counts();
            Assert.Equal(counts.GetProperty("employees").GetInt32(), employees.Select(e => e.EmployeeId).Distinct().Count());
            Assert.Equal(counts.GetProperty("workers").GetInt32(), workers.Select(w => w.WorkerId).Distinct().Count());
            Assert.Equal(counts.GetProperty("timesheets").GetInt32(), timecards.Count);
            Assert.Equal(13, payRuns.Count);
            Assert.True(metrics.PagesFetched >= 10, $"expected paging, fetched {metrics.PagesFetched} pages");
            Assert.Equal(2, metrics.TokenRequests);   // one per system
        }
    }

    [Fact]
    public async Task Hris_credentials_are_refused_by_the_payroll_provider()
    {
        await using var host = new MockSystemsHost();
        var metrics = new SyncMetrics();
        // Each system issues its own credentials: the HRIS client id and secret mean nothing to the payroll provider.
        var crossed = MockSystemsHost.HrisOptions();
        crossed.BaseUrl = new Uri("http://localhost/payroll/");
        var (api, lifetime) = ApiClientFactory.Create(crossed, metrics, () => host.Server.CreateHandler());
        using (lifetime)
        {
            await Assert.ThrowsAsync<ApiAuthenticationException>(() => All(new PayrollClient(api).GetWorkersAsync(CancellationToken.None)));
        }
    }

    [Fact]
    public async Task Injected_503s_and_429s_are_ridden_out_without_losing_a_row()
    {
        await using var host = new MockSystemsHost(new() { ["MockSystems:FailEveryNthRequest"] = "3", ["MockSystems:RateLimitEveryNthRequest"] = "5" });
        var metrics = new SyncMetrics();
        var (payroll, lifetime) = Payroll(host, metrics);
        using (lifetime)
        {
            var timecards = await All(payroll.GetTimecardsAsync(CancellationToken.None));

            Assert.Equal(Counts().GetProperty("timesheets").GetInt32(), timecards.Count);
            Assert.Equal(timecards.Count, timecards.Select(t => t.TimesheetId).Distinct().Count());
            Assert.True(metrics.HttpRetries > 5, $"expected the fault injector to force retries, saw {metrics.HttpRetries}");
        }
    }

    [Fact]
    public async Task A_token_the_server_stops_accepting_is_replaced_mid_run()
    {
        await using var host = new MockSystemsHost(new() { ["MockSystems:TokenMaxUses"] = "4" });
        var metrics = new SyncMetrics();
        var (payroll, lifetime) = Payroll(host, metrics);
        using (lifetime)
        {
            var timecards = await All(payroll.GetTimecardsAsync(CancellationToken.None));

            Assert.Equal(Counts().GetProperty("timesheets").GetInt32(), timecards.Count);
            Assert.True(metrics.TokenRequests >= 5, $"expected several token refreshes, saw {metrics.TokenRequests}");
        }
    }

    [Fact]
    public async Task A_wrong_secret_fails_fast_with_a_clear_message()
    {
        await using var host = new MockSystemsHost();
        var (payroll, lifetime) = Payroll(host, new SyncMetrics(), secret: "wrong-secret");
        using (lifetime)
        {
            var error = await Assert.ThrowsAsync<ApiAuthenticationException>(() => All(payroll.GetWorkersAsync(CancellationToken.None)));
            Assert.Contains("Payroll token endpoint", error.Message, StringComparison.Ordinal);
            Assert.Contains("invalid_client", error.Message, StringComparison.Ordinal);
            Assert.DoesNotContain("wrong-secret", error.Message, StringComparison.Ordinal);
        }
    }

    [Fact]
    public async Task An_unknown_pay_run_is_a_404_that_is_not_retried()
    {
        await using var host = new MockSystemsHost();
        var metrics = new SyncMetrics();
        var (payroll, lifetime) = Payroll(host, metrics);
        using (lifetime)
        {
            var error = await Assert.ThrowsAsync<SourceApiException>(() => All(payroll.GetPayLinesAsync("PR-1999-01", CancellationToken.None)));
            Assert.Equal(System.Net.HttpStatusCode.NotFound, error.Status);
            Assert.Equal(0, metrics.HttpRetries);
        }
    }
}

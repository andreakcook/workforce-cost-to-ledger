using System.Net;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.Extensions.Configuration;
using MockSystems;

namespace WorkforceSync.Tests;

internal static class Repo
{
    /// <summary>The repository root, found by walking up from the test binaries to the solution file.</summary>
    public static string Root { get; } = Find();

    public static string Path(params string[] parts) => System.IO.Path.Combine([Root, .. parts]);

    private static string Find()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir is not null; dir = dir.Parent)
        {
            if (File.Exists(System.IO.Path.Combine(dir.FullName, "WorkforceCost.slnx")))
            {
                return dir.FullName;
            }
        }
        throw new DirectoryNotFoundException("WorkforceCost.slnx not found above the test output folder.");
    }
}

/// <summary>Answers each call from a script, and records what was sent.</summary>
internal sealed class ScriptedHandler(Func<HttpRequestMessage, int, HttpResponseMessage> respond) : HttpMessageHandler
{
    private int _calls;

    public List<string?> AuthorizationHeaders { get; } = [];

    public int Calls => _calls;

    public static HttpResponseMessage Status(HttpStatusCode status, string body = "{}") =>
        new(status) { Content = new StringContent(body, System.Text.Encoding.UTF8, "application/json") };

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var call = Interlocked.Increment(ref _calls);
        lock (AuthorizationHeaders)
        {
            AuthorizationHeaders.Add(request.Headers.Authorization?.ToString());
        }
        return Task.FromResult(respond(request, call));
    }
}

/// <summary>The mock HRIS and payroll provider hosted in memory: no port, no network, the same code that runs with dotnet run.</summary>
internal sealed class MockSystemsHost(Dictionary<string, string?>? overrides = null) : WebApplicationFactory<MockSystemsOptions>
{
    // Throwaway values for the in-memory test server only. Real runs read Hris__ClientSecret and Payroll__ClientSecret from the environment.
    public const string HrisClientId = "workforce-sync-hris-test";
    public const string HrisSecret = "test-only-hris-secret";
    public const string PayrollClientId = "workforce-sync-payroll-test";
    public const string PayrollSecret = "test-only-payroll-secret";

    protected override void ConfigureWebHost(IWebHostBuilder builder)
    {
        builder.UseContentRoot(Repo.Path("src", "MockSystems"));
        builder.ConfigureAppConfiguration((_, config) =>
        {
            var settings = new Dictionary<string, string?>
            {
                ["MockSystems:Hris:ClientId"] = HrisClientId,
                ["MockSystems:Hris:ClientSecret"] = HrisSecret,
                ["MockSystems:Payroll:ClientId"] = PayrollClientId,
                ["MockSystems:Payroll:ClientSecret"] = PayrollSecret,
                ["MockSystems:DataDirectory"] = Repo.Path("data"),
                ["MockSystems:FailEveryNthRequest"] = "0",
                ["MockSystems:RateLimitEveryNthRequest"] = "0",
                ["MockSystems:TokenMaxUses"] = "0",
            };
            foreach (var (key, value) in overrides ?? [])
            {
                settings[key] = value;
            }
            config.AddInMemoryCollection(settings);
        });
    }

    public static Sources.ApiSourceOptions HrisOptions(string? secret = null, int pageSize = 250) =>
        Options("Hris", "http://localhost/hris/", HrisClientId, secret ?? HrisSecret, pageSize);

    public static Sources.ApiSourceOptions PayrollOptions(string? secret = null, int pageSize = 250) =>
        Options("Payroll", "http://localhost/payroll/", PayrollClientId, secret ?? PayrollSecret, pageSize);

    private static Sources.ApiSourceOptions Options(string name, string baseUrl, string clientId, string secret, int pageSize) => new()
    {
        Name = name,
        BaseUrl = new Uri(baseUrl),
        ClientId = clientId,
        ClientSecret = secret,
        PageSize = pageSize,
        MaxAttempts = 5,
        BaseDelayMilliseconds = 1,
        MaxDelayMilliseconds = 5,
        TimeoutSeconds = 30,
    };
}

/// <summary>
/// A test that needs SQL Server. It runs when WF_TEST_SQL holds a connection string (the container in
/// docker-compose.yml), and is reported as skipped, never silently passed, when it does not.
/// </summary>
[AttributeUsage(AttributeTargets.Method)]
internal sealed class SqlFactAttribute : FactAttribute
{
    public SqlFactAttribute()
    {
        // Same rule as the service: a local .env fills in what the environment does not already set.
        DotEnv.Load(Repo.Path(".env"));
        if (string.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("WF_TEST_SQL")))
        {
            Skip = "Set WF_TEST_SQL to a SQL Server connection string (in .env or the environment; see README, Runbook) to run the SQL tests.";
        }
    }
}

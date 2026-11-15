using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;
using WorkforceSync;
using WorkforceSync.Data;
using WorkforceSync.Finance;
using WorkforceSync.Sources;

// Usage (from the repo root):
//   dotnet run --project src/WorkforceSync -- deploy          create or upgrade the database from sql/
//   dotnet run --project src/WorkforceSync -- sync            one sync run: HRIS + payroll provider APIs and finance files into SQL Server
//   dotnet run --project src/WorkforceSync -- export          write view/results.json and view/results.js
// Settings: src/WorkforceSync/appsettings.json, then environment variables (Hris__ClientSecret,
// Payroll__ClientSecret, ConnectionStrings__WorkforceDb, ...), then a local .env file for development. See .env.example.
var command = args.FirstOrDefault()?.ToLowerInvariant();
if (command is not ("deploy" or "sync" or "export"))
{
    await Console.Error.WriteLineAsync("Usage: WorkforceSync deploy | sync | export [--out view]");
    return 2;
}

var repoRoot = Directory.GetCurrentDirectory();
DotEnv.Load(Path.Combine(repoRoot, ".env"));
var configuration = new ConfigurationBuilder()
    .SetBasePath(AppContext.BaseDirectory)
    .AddJsonFile("appsettings.json", optional: false)
    .AddEnvironmentVariables()
    .AddCommandLine(args.Skip(1).ToArray(), new Dictionary<string, string> { ["--out"] = "Export:Out" })
    .Build();

using var loggerFactory = LoggerFactory.Create(b => b.AddSimpleConsole(o => { o.SingleLine = true; o.TimestampFormat = "HH:mm:ss "; }));
var connectionString = configuration.GetConnectionString("WorkforceDb");
if (string.IsNullOrWhiteSpace(connectionString))
{
    await Console.Error.WriteLineAsync("ConnectionStrings__WorkforceDb is not set. See .env.example.");
    return 2;
}

using var cancel = new CancellationTokenSource();
Console.CancelKeyPress += (_, e) => { e.Cancel = true; cancel.Cancel(); };

try
{
    switch (command)
    {
        case "deploy":
            var sqlFolder = Path.Combine(repoRoot, configuration["Database:SqlFolder"] ?? "sql");
            await DatabaseDeployer.DeployAsync(connectionString, sqlFolder, cancel.Token);
            Console.WriteLine($"Deployed {sqlFolder} to the database.");
            return 0;

        case "export":
            var outFolder = Path.Combine(repoRoot, configuration["Export:Out"] ?? "view");
            var labels = configuration.GetSection("Labels").GetChildren()
                .Where(c => !c.Key.StartsWith('_') && c.Value is not null)
                .ToDictionary(c => c.Key, c => c.Value!, StringComparer.Ordinal);
            await ResultsExporter.ExportAsync(connectionString, outFolder, labels, cancel.Token);
            Console.WriteLine($"Wrote results to {outFolder}.");
            return 0;

        default:
            var hrisOptions = Source(configuration, "Hris");
            var payrollOptions = Source(configuration, "Payroll");
            var financeOptions = configuration.GetSection(FinanceOptions.Section).Get<FinanceOptions>() ?? new FinanceOptions();
            var metrics = new SyncMetrics();
            var (hrisApi, hrisLifetime) = ApiClientFactory.Create(hrisOptions, metrics);
            var (payrollApi, payrollLifetime) = ApiClientFactory.Create(payrollOptions, metrics);
            using (hrisLifetime)
            using (payrollLifetime)
            {
                var runner = new SyncRunner(new HrisClient(hrisApi), new PayrollClient(payrollApi), metrics, financeOptions, repoRoot,
                    new SyncRepository(connectionString), new StagingWriter(connectionString), loggerFactory.CreateLogger<SyncRunner>());
                var summary = await runner.RunAsync(
                    $"HRIS {hrisOptions.BaseUrl} + payroll {payrollOptions.BaseUrl} + finance files {financeOptions.Folder}", cancel.Token);
                Console.WriteLine($"Run {summary.SyncRunId}: {summary.Status}. Inserted {summary.RowsInserted}, updated {summary.RowsUpdated}, " +
                                  $"rejected {summary.RowsRejected}. HTTP retries {summary.HttpRetries}, token requests {summary.TokenRequests}.");
            }
            return 0;
    }
}
#pragma warning disable CA1031 // The process boundary: report any failure in one line and exit non-zero for the scheduler.
catch (Exception ex)
#pragma warning restore CA1031
{
    await Console.Error.WriteLineAsync($"{command} failed. {ex.GetType().Name}: {ex.Message}");
    return 1;
}

static ApiSourceOptions Source(IConfiguration configuration, string name)
{
    var options = configuration.GetSection(name).Get<ApiSourceOptions>() ?? new ApiSourceOptions();
    options.Name = name;
    return options;
}

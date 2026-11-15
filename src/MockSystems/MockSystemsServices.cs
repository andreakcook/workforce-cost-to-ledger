using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Options;

namespace MockSystems;

public sealed class ClientCredentials
{
    public string ClientId { get; set; } = string.Empty;

    public string ClientSecret { get; set; } = string.Empty;

    public bool IsComplete => !string.IsNullOrWhiteSpace(ClientId) && !string.IsNullOrWhiteSpace(ClientSecret);
}

/// <summary>Settings for both mock systems. Credentials come from environment variables, never from a file in the repo.</summary>
public sealed class MockSystemsOptions
{
    public const string Section = "MockSystems";

    public ClientCredentials Hris { get; set; } = new();

    public ClientCredentials Payroll { get; set; } = new();

    /// <summary>Folder holding hris/ and payroll/. Empty = find data/ above the app.</summary>
    public string DataDirectory { get; set; } = string.Empty;

    public int TokenLifetimeSeconds { get; set; } = 300;

    /// <summary>A token stops working after this many API calls (0 = never). Forces the client's 401 refresh path on demand.</summary>
    public int TokenMaxUses { get; set; }

    /// <summary>Every Nth API call returns 503 (0 = never).</summary>
    public int FailEveryNthRequest { get; set; }

    /// <summary>Every Nth API call returns 429 with Retry-After: 1 (0 = never).</summary>
    public int RateLimitEveryNthRequest { get; set; }

    public int MaxPageSize { get; set; } = 500;
}

/// <summary>The sample data, loaded once. Read-only after startup.</summary>
public sealed class SampleDataStore
{
    public SampleDataStore(IOptions<MockSystemsOptions> options, IWebHostEnvironment environment)
    {
        var root = string.IsNullOrWhiteSpace(options.Value.DataDirectory)
            ? FindDataDirectory(environment.ContentRootPath)
            : options.Value.DataDirectory;
        Employees = Load(root, "hris", "employees.json");
        Workers = Load(root, "payroll", "workers.json");
        Timecards = Load(root, "payroll", "timecards.json");
        PayRuns = Load(root, "payroll", "pay_runs.json");
        PayLines = Load(root, "payroll", "pay_lines.json");
    }

    public IReadOnlyList<JsonObject> Employees { get; }

    public IReadOnlyList<JsonObject> Workers { get; }

    public IReadOnlyList<JsonObject> Timecards { get; }

    public IReadOnlyList<JsonObject> PayRuns { get; }

    public IReadOnlyList<JsonObject> PayLines { get; }

    private static List<JsonObject> Load(string root, string system, string file)
    {
        var path = Path.Combine(root, system, file);
        if (!File.Exists(path))
        {
            throw new FileNotFoundException($"Mock data file not found: {path}. Run scripts/generate_sample_data.py first.", path);
        }
        var array = JsonNode.Parse(File.ReadAllText(path))?.AsArray()
            ?? throw new InvalidDataException($"{path} is not a JSON array.");
        return array.Select(n => n!.AsObject()).ToList();
    }

    private static string FindDataDirectory(string start)
    {
        for (var dir = new DirectoryInfo(start); dir is not null; dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, "data");
            if (Directory.Exists(Path.Combine(candidate, "payroll")))
            {
                return candidate;
            }
        }
        throw new DirectoryNotFoundException($"No data/ folder found above {start}. Set MockSystems:DataDirectory.");
    }
}

/// <summary>Issues opaque bearer tokens per system and checks them on every API call.</summary>
public sealed class TokenStore(IOptions<MockSystemsOptions> options, TimeProvider time)
{
    private readonly ConcurrentDictionary<string, TokenState> _tokens = new(StringComparer.Ordinal);

    public (string Value, TimeSpan Lifetime) Issue(string audience)
    {
        var value = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32));
        var lifetime = TimeSpan.FromSeconds(options.Value.TokenLifetimeSeconds);
        _tokens[value] = new TokenState(audience, time.GetUtcNow() + lifetime);
        return (value, lifetime);
    }

    public bool TryUse(string token, string audience)
    {
        if (!_tokens.TryGetValue(token, out var state) || state.Audience != audience || time.GetUtcNow() >= state.ExpiresAt)
        {
            return false;
        }
        var uses = Interlocked.Increment(ref state.Uses);
        return options.Value.TokenMaxUses <= 0 || uses <= options.Value.TokenMaxUses;
    }

    private sealed class TokenState(string audience, DateTimeOffset expiresAt)
    {
        public string Audience { get; } = audience;

        public DateTimeOffset ExpiresAt { get; } = expiresAt;

        public int Uses;
    }
}

/// <summary>Turns every Nth call into a transient failure, so the client's retry path runs in every test.</summary>
public sealed class FaultInjector(IOptions<MockSystemsOptions> options)
{
    private int _count;

    public int NextFault()
    {
        var n = Interlocked.Increment(ref _count);
        var o = options.Value;
        if (o.RateLimitEveryNthRequest > 0 && n % o.RateLimitEveryNthRequest == 0)
        {
            return StatusCodes.Status429TooManyRequests;
        }
        if (o.FailEveryNthRequest > 0 && n % o.FailEveryNthRequest == 0)
        {
            return StatusCodes.Status503ServiceUnavailable;
        }
        return 0;
    }
}

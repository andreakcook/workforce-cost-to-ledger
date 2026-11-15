namespace WorkforceSync.Sources;

/// <summary>
/// How to reach one source system's API (the HRIS or the payroll provider). The client id and secret come from
/// environment variables (Hris__ClientId, Payroll__ClientSecret, ...) or a secrets store, never from appsettings.json.
/// </summary>
internal sealed class ApiSourceOptions
{
    /// <summary>The settings section and the name used in messages: "Hris" or "Payroll".</summary>
    public string Name { get; set; } = "Source";

    public Uri? BaseUrl { get; set; }

    public string TokenPath { get; set; } = "oauth2/token";

    public string ClientId { get; set; } = string.Empty;

    public string ClientSecret { get; set; } = string.Empty;

    public string Scope { get; set; } = string.Empty;

    public int PageSize { get; set; } = 200;

    public int MaxAttempts { get; set; } = 5;

    public int BaseDelayMilliseconds { get; set; } = 500;

    public int MaxDelayMilliseconds { get; set; } = 10_000;

    public int TimeoutSeconds { get; set; } = 30;

    public void Validate()
    {
        var problems = new List<string>();
        if (BaseUrl is null || !BaseUrl.IsAbsoluteUri)
        {
            problems.Add($"{Name}:BaseUrl must be an absolute URL.");
        }
        if (string.IsNullOrWhiteSpace(ClientId))
        {
            problems.Add($"{Name}:ClientId is missing (set the {Name}__ClientId environment variable).");
        }
        if (string.IsNullOrWhiteSpace(ClientSecret))
        {
            problems.Add($"{Name}:ClientSecret is missing (set the {Name}__ClientSecret environment variable).");
        }
        if (PageSize is < 1 or > 1000)
        {
            problems.Add($"{Name}:PageSize must be between 1 and 1000.");
        }
        if (MaxAttempts is < 1 or > 10)
        {
            problems.Add($"{Name}:MaxAttempts must be between 1 and 10.");
        }
        if (problems.Count > 0)
        {
            throw new InvalidOperationException($"{Name} settings are incomplete: " + string.Join(" ", problems));
        }
    }

    public RetryPolicy ToRetryPolicy() => new(
        MaxAttempts,
        TimeSpan.FromMilliseconds(BaseDelayMilliseconds),
        TimeSpan.FromMilliseconds(MaxDelayMilliseconds),
        TimeSpan.FromSeconds(TimeoutSeconds));
}

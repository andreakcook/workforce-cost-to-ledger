using System.Globalization;
using System.Net;
using System.Net.Http.Json;
using System.Runtime.CompilerServices;
using System.Text.Json;

namespace WorkforceSync.Sources;

/// <summary>Counters the run log records: how hard did the sync have to work tonight, across both APIs.</summary>
internal sealed class SyncMetrics
{
    private int _pages;
    private int _retries;
    private int _tokenRequests;

    public int PagesFetched => Volatile.Read(ref _pages);

    public int HttpRetries => Volatile.Read(ref _retries);

    public int TokenRequests => Volatile.Read(ref _tokenRequests);

    public void RecordPage() => Interlocked.Increment(ref _pages);

    public void RecordRetry() => Interlocked.Increment(ref _retries);

    public void RecordTokenRequest() => Interlocked.Increment(ref _tokenRequests);
}

/// <summary>An API call that still failed after the retry policy gave up, or a 4xx that retrying would not fix.</summary>
internal sealed class SourceApiException(string message, HttpStatusCode? status) : Exception(message)
{
    public HttpStatusCode? Status { get; } = status;
}

// What each system sends. Everything is nullable on purpose: a missing field lands in staging as NULL
// and gets a reject reason in SQL, instead of failing the whole run in the client.

/// <summary>HRIS: the record of who works here, in which position, at what approved rate.</summary>
internal sealed record HrisEmployee(string? EmployeeId, string? FirstName, string? LastName, string? PositionId, string? JobTitle,
    string? CostCenter, string? PayType, decimal? PayRate, string? HireDate, string? TerminationDate, string? Status, string? UpdatedAt);

/// <summary>Payroll provider: its own worker id, linked to the HRIS only by employee number.</summary>
internal sealed record PayrollWorker(string? WorkerId, string? EmployeeNumber, string? FirstName, string? LastName, string? PayType,
    decimal? PayRate, string? HomeCostCenter, string? HireDate, string? TerminationDate, string? Status);

internal sealed record PayrollTimecard(string? TimesheetId, string? WorkerId, string? WeekEnding, string? CostCenter,
    decimal? RegularHours, decimal? OvertimeHours, bool? Approved);

internal sealed record PayrollRun(string? PayRunId, string? PeriodStart, string? PeriodEnd, string? PayDate, string? Status);

internal sealed record PayrollLine(string? PayLineId, string? PayRunId, string? WorkerId, string? CostCenter,
    string? EarningCode, decimal? Hours, decimal? Amount);

/// <summary>Reads every page of a collection. Retries and tokens are handled by the handlers underneath.</summary>
internal sealed class PagedApiClient(HttpClient http, ApiSourceOptions options, SyncMetrics metrics)
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    public string Name => options.Name;

    public async IAsyncEnumerable<T> GetAllAsync<T>(string path, [EnumeratorCancellation] CancellationToken cancellationToken)
    {
        for (var page = 1; ; page++)
        {
            var url = string.Create(CultureInfo.InvariantCulture, $"{path}?page={page}&pageSize={options.PageSize}");
            using var response = await http.GetAsync(new Uri(url, UriKind.Relative), cancellationToken).ConfigureAwait(false);
            if (!response.IsSuccessStatusCode)
            {
                var body = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
                var snippet = body.Length > 200 ? body[..200] : body;
                throw new SourceApiException($"{options.Name}: GET {path} page {page} failed with {(int)response.StatusCode}: {snippet}", response.StatusCode);
            }

            var envelope = await response.Content.ReadFromJsonAsync<PageEnvelope<T>>(Json, cancellationToken).ConfigureAwait(false)
                ?? throw new SourceApiException($"{options.Name}: GET {path} page {page} returned an empty body.", response.StatusCode);
            metrics.RecordPage();
            foreach (var item in envelope.Data)
            {
                yield return item;
            }
            if (page >= envelope.TotalPages)
            {
                yield break;
            }
        }
    }

    private sealed record PageEnvelope<T>(IReadOnlyList<T> Data, int Page, int PageSize, int TotalCount, int TotalPages);
}

/// <summary>The HRIS API: employees.</summary>
internal sealed class HrisClient(PagedApiClient api)
{
    public IAsyncEnumerable<HrisEmployee> GetEmployeesAsync(CancellationToken cancellationToken) =>
        api.GetAllAsync<HrisEmployee>("v1/employees", cancellationToken);
}

/// <summary>The payroll provider's API: workers, timecards, pay runs and their earnings lines.</summary>
internal sealed class PayrollClient(PagedApiClient api)
{
    public IAsyncEnumerable<PayrollWorker> GetWorkersAsync(CancellationToken cancellationToken) =>
        api.GetAllAsync<PayrollWorker>("v1/workers", cancellationToken);

    public IAsyncEnumerable<PayrollTimecard> GetTimecardsAsync(CancellationToken cancellationToken) =>
        api.GetAllAsync<PayrollTimecard>("v1/timecards", cancellationToken);

    public IAsyncEnumerable<PayrollRun> GetPayRunsAsync(CancellationToken cancellationToken) =>
        api.GetAllAsync<PayrollRun>("v1/pay-runs", cancellationToken);

    public IAsyncEnumerable<PayrollLine> GetPayLinesAsync(string payRunId, CancellationToken cancellationToken) =>
        api.GetAllAsync<PayrollLine>($"v1/pay-runs/{Uri.EscapeDataString(payRunId)}/lines", cancellationToken);
}

/// <summary>Builds the handler chain for one source: retry outermost, then bearer token, then the network (or an in-memory test server).</summary>
internal static class ApiClientFactory
{
    public static (PagedApiClient Client, IDisposable Lifetime) Create(ApiSourceOptions options, SyncMetrics metrics,
        Func<HttpMessageHandler>? innerHandler = null, TimeProvider? time = null)
    {
        options.Validate();
        var policy = options.ToRetryPolicy();
        Func<HttpMessageHandler> network = innerHandler ?? (() => new SocketsHttpHandler { PooledConnectionLifetime = TimeSpan.FromMinutes(5) });

        var tokenClient = new HttpClient(new RetryHandler(policy, metrics, time) { InnerHandler = network() })
        {
            BaseAddress = options.BaseUrl,
            Timeout = Timeout.InfiniteTimeSpan,
        };
        var tokens = new ClientCredentialsTokenProvider(tokenClient, options, metrics, time);
        var apiClient = new HttpClient(new RetryHandler(policy, metrics, time) { InnerHandler = new BearerTokenHandler(tokens) { InnerHandler = network() } })
        {
            BaseAddress = options.BaseUrl,
            Timeout = Timeout.InfiniteTimeSpan,
        };
        return (new PagedApiClient(apiClient, options, metrics), new Disposables(apiClient, tokens, tokenClient));
    }

    private sealed class Disposables(params IDisposable[] items) : IDisposable
    {
        public void Dispose()
        {
            foreach (var item in items)
            {
                item.Dispose();
            }
        }
    }
}

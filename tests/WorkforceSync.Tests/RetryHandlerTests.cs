using System.Net;
using System.Net.Http.Headers;
using WorkforceSync.Sources;

namespace WorkforceSync.Tests;

public class RetryHandlerTests
{
    private static readonly RetryPolicy Policy = new(4, TimeSpan.FromMilliseconds(100), TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(30));

    private static (HttpClient Client, List<TimeSpan> Waits, SyncMetrics Metrics) Build(ScriptedHandler inner, RetryPolicy? policy = null)
    {
        var waits = new List<TimeSpan>();
        var metrics = new SyncMetrics();
        var handler = new RetryHandler(policy ?? Policy, metrics, delay: (wait, _) => { waits.Add(wait); return Task.CompletedTask; }, jitter: () => 0.5)
        {
            InnerHandler = inner,
        };
        return (new HttpClient(handler) { BaseAddress = new Uri("http://hris.test/") }, waits, metrics);
    }

    [Fact]
    public async Task Transient_failures_are_retried_with_doubling_waits_until_success()
    {
        var inner = new ScriptedHandler((_, call) => call < 3
            ? ScriptedHandler.Status(HttpStatusCode.ServiceUnavailable)
            : ScriptedHandler.Status(HttpStatusCode.OK));
        var (client, waits, metrics) = Build(inner);

        using var response = await client.GetAsync(new Uri("api/v1/employees", UriKind.Relative));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal(3, inner.Calls);
        Assert.Equal([TimeSpan.FromMilliseconds(100), TimeSpan.FromMilliseconds(200)], waits);
        Assert.Equal(2, metrics.HttpRetries);
    }

    [Fact]
    public async Task Retry_after_from_a_429_is_honored()
    {
        var inner = new ScriptedHandler((_, call) =>
        {
            if (call > 1)
            {
                return ScriptedHandler.Status(HttpStatusCode.OK);
            }
            var throttled = ScriptedHandler.Status(HttpStatusCode.TooManyRequests);
            throttled.Headers.RetryAfter = new RetryConditionHeaderValue(TimeSpan.FromSeconds(1));
            return throttled;
        });
        var (client, waits, _) = Build(inner);

        using var response = await client.GetAsync(new Uri("api/v1/timesheets", UriKind.Relative));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal([TimeSpan.FromSeconds(1)], waits);
    }

    [Fact]
    public async Task A_client_error_is_never_retried()
    {
        var inner = new ScriptedHandler((_, _) => ScriptedHandler.Status(HttpStatusCode.BadRequest));
        var (client, waits, metrics) = Build(inner);

        using var response = await client.GetAsync(new Uri("api/v1/employees", UriKind.Relative));

        Assert.Equal(HttpStatusCode.BadRequest, response.StatusCode);
        Assert.Equal(1, inner.Calls);
        Assert.Empty(waits);
        Assert.Equal(0, metrics.HttpRetries);
    }

    [Fact]
    public async Task After_the_last_attempt_the_failure_is_returned_not_hidden()
    {
        var inner = new ScriptedHandler((_, _) => ScriptedHandler.Status(HttpStatusCode.BadGateway));
        var (client, waits, _) = Build(inner);

        using var response = await client.GetAsync(new Uri("api/v1/employees", UriKind.Relative));

        Assert.Equal(HttpStatusCode.BadGateway, response.StatusCode);
        Assert.Equal(4, inner.Calls);
        Assert.Equal(3, waits.Count);
    }

    [Fact]
    public async Task Connection_errors_are_retried()
    {
        var inner = new ScriptedHandler((_, call) => call == 1
            ? throw new HttpRequestException("connection reset")
            : ScriptedHandler.Status(HttpStatusCode.OK));
        var (client, _, metrics) = Build(inner);

        using var response = await client.GetAsync(new Uri("api/v1/pay-runs", UriKind.Relative));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal(1, metrics.HttpRetries);
    }

    [Fact]
    public async Task Caller_cancellation_stops_retrying_at_once()
    {
        using var cancel = new CancellationTokenSource();
        var inner = new ScriptedHandler((_, _) =>
        {
            cancel.Cancel();
            return ScriptedHandler.Status(HttpStatusCode.ServiceUnavailable);
        });
        var waits = new List<TimeSpan>();
        var handler = new RetryHandler(Policy, new SyncMetrics(),
            delay: (wait, token) => { waits.Add(wait); return Task.Delay(wait, token); }, jitter: () => 0.5) { InnerHandler = inner };
        using var cancellable = new HttpClient(handler) { BaseAddress = new Uri("http://hris.test/") };

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            cancellable.GetAsync(new Uri("api/v1/employees", UriKind.Relative), cancel.Token));
        Assert.Equal(1, inner.Calls);
        Assert.Empty(waits);
    }

    [Theory]
    [InlineData(1, 0.0, 75)]
    [InlineData(1, 1.0, 125)]
    [InlineData(3, 0.5, 400)]
    [InlineData(10, 0.5, 2000)]   // capped at MaxDelay
    public void Backoff_doubles_with_bounded_jitter_and_a_ceiling(int attempt, double jitter, int expectedMilliseconds)
    {
        var wait = Policy.DelayFor(attempt, null, DateTimeOffset.UnixEpoch, jitter);
        Assert.Equal(TimeSpan.FromMilliseconds(expectedMilliseconds), wait);
    }
}

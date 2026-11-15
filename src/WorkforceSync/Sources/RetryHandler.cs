using System.Net;
using System.Net.Http.Headers;

namespace WorkforceSync.Sources;

/// <summary>
/// The retry rules, in one place. A client build would use Microsoft.Extensions.Http.Resilience;
/// this demo keeps the policy as plain code so a reviewer can read every rule (docs/decisions.md).
/// </summary>
/// <param name="MaxAttempts">Total tries, including the first.</param>
/// <param name="BaseDelay">Wait before the first retry; doubles each time.</param>
/// <param name="MaxDelay">No single wait is longer than this, including a server's Retry-After.</param>
/// <param name="AttemptTimeout">One try that takes longer than this counts as a transient failure.</param>
internal sealed record RetryPolicy(int MaxAttempts, TimeSpan BaseDelay, TimeSpan MaxDelay, TimeSpan AttemptTimeout)
{
    /// <summary>
    /// Exponential backoff with jitter, so many clients that failed together do not retry together.
    /// jitter is 0..1; 0.5 gives exactly BaseDelay * 2^(attempt-1). A server's Retry-After wins when present.
    /// </summary>
    public TimeSpan DelayFor(int attempt, RetryConditionHeaderValue? retryAfter, DateTimeOffset now, double jitter)
    {
        TimeSpan wait;
        if (retryAfter?.Delta is { } delta)
        {
            wait = delta;
        }
        else if (retryAfter?.Date is { } date)
        {
            wait = date - now;
        }
        else
        {
            var exponential = BaseDelay.TotalMilliseconds * Math.Pow(2, attempt - 1);
            wait = TimeSpan.FromMilliseconds(exponential * (0.75 + (0.5 * Math.Clamp(jitter, 0, 1))));
        }
        if (wait < TimeSpan.Zero)
        {
            wait = TimeSpan.Zero;
        }
        return wait > MaxDelay ? MaxDelay : wait;
    }

    /// <summary>Statuses worth another try: timeouts, throttling and server-side hiccups. Never 4xx client errors.</summary>
    public static bool IsTransient(HttpStatusCode status) => status is HttpStatusCode.RequestTimeout
        or HttpStatusCode.TooManyRequests
        or HttpStatusCode.InternalServerError
        or HttpStatusCode.BadGateway
        or HttpStatusCode.ServiceUnavailable
        or HttpStatusCode.GatewayTimeout;
}

/// <summary>Retries transient failures with backoff. Sits outermost, so each retry also gets a fresh token if needed.</summary>
internal sealed class RetryHandler : DelegatingHandler
{
    private readonly RetryPolicy _policy;
    private readonly SyncMetrics _metrics;
    private readonly TimeProvider _time;
    private readonly Func<TimeSpan, CancellationToken, Task> _delay;
    private readonly Func<double> _jitter;

    public RetryHandler(RetryPolicy policy, SyncMetrics metrics, TimeProvider? time = null,
                        Func<TimeSpan, CancellationToken, Task>? delay = null, Func<double>? jitter = null)
    {
        _policy = policy;
        _metrics = metrics;
        _time = time ?? TimeProvider.System;
        _delay = delay ?? ((wait, token) => Task.Delay(wait, _time, token));
        _jitter = jitter ?? Random.Shared.NextDouble;
    }

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        for (var attempt = 1; ; attempt++)
        {
            var last = attempt >= _policy.MaxAttempts;
            HttpResponseMessage? response = null;
            using (var attemptTimeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken))
            {
                attemptTimeout.CancelAfter(_policy.AttemptTimeout);
                try
                {
                    response = await base.SendAsync(request, attemptTimeout.Token).ConfigureAwait(false);
                }
                catch (HttpRequestException) when (!last)
                {
                    // Connection refused, reset or DNS hiccup: transient. Fall through to the wait.
                }
                catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested && !last)
                {
                    // This attempt timed out; the caller did not cancel. Transient.
                }
                catch (OperationCanceledException ex) when (!cancellationToken.IsCancellationRequested)
                {
                    throw new TimeoutException($"{request.Method} {request.RequestUri?.AbsolutePath} timed out on all {_policy.MaxAttempts} attempts.", ex);
                }
            }

            if (response is not null && (last || !RetryPolicy.IsTransient(response.StatusCode)))
            {
                return response;
            }

            if (cancellationToken.IsCancellationRequested)
            {
                response?.Dispose();
                cancellationToken.ThrowIfCancellationRequested();
            }

            var wait = _policy.DelayFor(attempt, response?.Headers.RetryAfter, _time.GetUtcNow(), _jitter());
            response?.Dispose();
            _metrics.RecordRetry();
            await _delay(wait, cancellationToken).ConfigureAwait(false);
        }
    }
}

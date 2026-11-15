using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json.Serialization;

namespace WorkforceSync.Sources;

/// <summary>Hands out a bearer token for API calls, and drops one the API has rejected.</summary>
internal interface IAccessTokenSource
{
    ValueTask<string> GetTokenAsync(CancellationToken cancellationToken);

    void Invalidate(string rejectedToken);
}

/// <summary>Raised when the token endpoint refuses the client. The message never contains the secret.</summary>
internal sealed class ApiAuthenticationException(string message) : Exception(message);

/// <summary>
/// OAuth 2.0 client credentials (RFC 6749 section 4.4). One token is shared by every call and refreshed
/// before it expires: at the earlier of one minute or half its lifetime ahead, so a slow page never
/// starts with a token about to die. A semaphore makes concurrent callers wait for one refresh
/// instead of each requesting their own.
/// </summary>
internal sealed class ClientCredentialsTokenProvider(HttpClient tokenClient, ApiSourceOptions options, SyncMetrics metrics, TimeProvider? time = null)
    : IAccessTokenSource, IDisposable
{
    private static readonly TimeSpan MaxRefreshMargin = TimeSpan.FromMinutes(1);
    private readonly TimeProvider _time = time ?? TimeProvider.System;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private volatile CachedToken? _current;

    public async ValueTask<string> GetTokenAsync(CancellationToken cancellationToken)
    {
        var current = _current;
        if (current is not null && _time.GetUtcNow() < current.RefreshAt)
        {
            return current.Value;
        }

        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            current = _current;
            if (current is not null && _time.GetUtcNow() < current.RefreshAt)
            {
                return current.Value;
            }
            current = await RequestTokenAsync(cancellationToken).ConfigureAwait(false);
            _current = current;
            return current.Value;
        }
        finally
        {
            _gate.Release();
        }
    }

    public void Invalidate(string rejectedToken)
    {
        // Only drop the token if it is still the one that was rejected; another caller may have refreshed already.
        var current = _current;
        if (current is not null && string.Equals(current.Value, rejectedToken, StringComparison.Ordinal))
        {
            Interlocked.CompareExchange(ref _current, null, current);
        }
    }

    public void Dispose() => _gate.Dispose();

    private async Task<CachedToken> RequestTokenAsync(CancellationToken cancellationToken)
    {
        var fields = new Dictionary<string, string> { ["grant_type"] = "client_credentials" };
        if (!string.IsNullOrWhiteSpace(options.Scope))
        {
            fields["scope"] = options.Scope;
        }
        using var request = new HttpRequestMessage(HttpMethod.Post, options.TokenPath) { Content = new FormUrlEncodedContent(fields) };
        // client_secret_basic: id and secret are form-encoded, then sent in the Authorization header (RFC 6749 section 2.3.1).
        var basic = $"{Uri.EscapeDataString(options.ClientId)}:{Uri.EscapeDataString(options.ClientSecret)}";
        request.Headers.Authorization = new AuthenticationHeaderValue("Basic", Convert.ToBase64String(Encoding.UTF8.GetBytes(basic)));

        var requestedAt = _time.GetUtcNow();
        using var response = await tokenClient.SendAsync(request, cancellationToken).ConfigureAwait(false);
        metrics.RecordTokenRequest();
        if (!response.IsSuccessStatusCode)
        {
            var error = await ReadErrorCodeAsync(response, cancellationToken).ConfigureAwait(false);
            throw new ApiAuthenticationException(
                $"The {options.Name} token endpoint refused client '{options.ClientId}' with {(int)response.StatusCode} ({error}). Check the client id and secret.");
        }

        var body = await response.Content.ReadFromJsonAsync<TokenResponse>(cancellationToken).ConfigureAwait(false);
        if (body is null || string.IsNullOrWhiteSpace(body.AccessToken) || body.ExpiresIn <= 0)
        {
            throw new ApiAuthenticationException($"The {options.Name} token endpoint returned a response without a usable access token.");
        }
        var lifetime = TimeSpan.FromSeconds(body.ExpiresIn);
        var margin = lifetime / 2 < MaxRefreshMargin ? lifetime / 2 : MaxRefreshMargin;
        return new CachedToken(body.AccessToken, requestedAt + lifetime - margin);
    }

    private static async Task<string> ReadErrorCodeAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        try
        {
            var error = await response.Content.ReadFromJsonAsync<TokenError>(cancellationToken).ConfigureAwait(false);
            return error?.Error ?? "no error code";
        }
        catch (System.Text.Json.JsonException)
        {
            return "response was not JSON";
        }
    }

    private sealed record CachedToken(string Value, DateTimeOffset RefreshAt);

    private sealed record TokenResponse(
        [property: JsonPropertyName("access_token")] string AccessToken,
        [property: JsonPropertyName("token_type")] string TokenType,
        [property: JsonPropertyName("expires_in")] int ExpiresIn);

    private sealed record TokenError([property: JsonPropertyName("error")] string? Error);
}

/// <summary>Adds the bearer token. On a 401 it drops the token, gets a new one and tries once more.</summary>
internal sealed class BearerTokenHandler(IAccessTokenSource tokens) : DelegatingHandler
{
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var token = await tokens.GetTokenAsync(cancellationToken).ConfigureAwait(false);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        var response = await base.SendAsync(request, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode != System.Net.HttpStatusCode.Unauthorized)
        {
            return response;
        }

        response.Dispose();
        tokens.Invalidate(token);
        token = await tokens.GetTokenAsync(cancellationToken).ConfigureAwait(false);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return await base.SendAsync(request, cancellationToken).ConfigureAwait(false);
    }
}

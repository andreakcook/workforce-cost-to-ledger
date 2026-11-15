using System.Net;
using Microsoft.Extensions.Time.Testing;
using WorkforceSync.Sources;

namespace WorkforceSync.Tests;

public class TokenProviderTests
{
    private static ApiSourceOptions Options() => new()
    {
        Name = "Hris",
        BaseUrl = new Uri("http://hris.test/"),
        ClientId = "client-a",
        ClientSecret = "unit-test-secret",
        Scope = "hris.read",
    };

    private static ScriptedHandler TokenEndpoint(int expiresIn = 600) => new((_, call) =>
        ScriptedHandler.Status(HttpStatusCode.OK, $$"""{"access_token":"token-{{call}}","token_type":"Bearer","expires_in":{{expiresIn}}}"""));

    private static ClientCredentialsTokenProvider Provider(ScriptedHandler endpoint, SyncMetrics metrics, TimeProvider time) =>
        new(new HttpClient(endpoint) { BaseAddress = new Uri("http://hris.test/") }, Options(), metrics, time);

    [Fact]
    public async Task One_token_is_reused_until_it_is_close_to_expiry()
    {
        var endpoint = TokenEndpoint(expiresIn: 600);
        var time = new FakeTimeProvider(DateTimeOffset.Parse("2026-11-14T02:00:00Z", System.Globalization.CultureInfo.InvariantCulture));
        var metrics = new SyncMetrics();
        using var provider = Provider(endpoint, metrics, time);

        Assert.Equal("token-1", await provider.GetTokenAsync(CancellationToken.None));
        time.Advance(TimeSpan.FromMinutes(8));          // 9 of 10 minutes is the refresh point
        Assert.Equal("token-1", await provider.GetTokenAsync(CancellationToken.None));
        time.Advance(TimeSpan.FromMinutes(1));
        Assert.Equal("token-2", await provider.GetTokenAsync(CancellationToken.None));
        Assert.Equal(2, metrics.TokenRequests);
    }

    [Fact]
    public async Task A_short_lived_token_is_refreshed_at_half_its_lifetime()
    {
        var endpoint = TokenEndpoint(expiresIn: 60);
        var time = new FakeTimeProvider();
        using var provider = Provider(endpoint, new SyncMetrics(), time);

        await provider.GetTokenAsync(CancellationToken.None);
        time.Advance(TimeSpan.FromSeconds(29));
        Assert.Equal("token-1", await provider.GetTokenAsync(CancellationToken.None));
        time.Advance(TimeSpan.FromSeconds(1));
        Assert.Equal("token-2", await provider.GetTokenAsync(CancellationToken.None));
    }

    [Fact]
    public async Task Concurrent_callers_share_one_token_request()
    {
        var endpoint = TokenEndpoint();
        var metrics = new SyncMetrics();
        using var provider = Provider(endpoint, metrics, new FakeTimeProvider());

        var tokens = await Task.WhenAll(Enumerable.Range(0, 20).Select(_ => provider.GetTokenAsync(CancellationToken.None).AsTask()));

        Assert.All(tokens, t => Assert.Equal("token-1", t));
        Assert.Equal(1, metrics.TokenRequests);
    }

    [Fact]
    public async Task Credentials_go_in_the_basic_header_and_never_in_an_error_message()
    {
        var endpoint = new ScriptedHandler((_, _) => ScriptedHandler.Status(HttpStatusCode.Unauthorized, """{"error":"invalid_client"}"""));
        using var provider = Provider(endpoint, new SyncMetrics(), new FakeTimeProvider());

        var error = await Assert.ThrowsAsync<ApiAuthenticationException>(() => provider.GetTokenAsync(CancellationToken.None).AsTask());

        Assert.StartsWith("Basic ", endpoint.AuthorizationHeaders.Single(), StringComparison.Ordinal);
        Assert.Contains("invalid_client", error.Message, StringComparison.Ordinal);
        Assert.DoesNotContain("unit-test-secret", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task A_rejected_token_is_replaced_and_the_call_is_tried_once_more()
    {
        var endpoint = TokenEndpoint();
        using var provider = Provider(endpoint, new SyncMetrics(), new FakeTimeProvider());
        var api = new ScriptedHandler((request, _) => request.Headers.Authorization?.Parameter == "token-1"
            ? ScriptedHandler.Status(HttpStatusCode.Unauthorized)
            : ScriptedHandler.Status(HttpStatusCode.OK));
        using var client = new HttpClient(new BearerTokenHandler(provider) { InnerHandler = api }) { BaseAddress = new Uri("http://hris.test/") };

        using var response = await client.GetAsync(new Uri("api/v1/employees", UriKind.Relative));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal(["Bearer token-1", "Bearer token-2"], api.AuthorizationHeaders);
    }

    [Fact]
    public async Task A_second_401_is_returned_rather_than_looping()
    {
        var endpoint = TokenEndpoint();
        using var provider = Provider(endpoint, new SyncMetrics(), new FakeTimeProvider());
        var api = new ScriptedHandler((_, _) => ScriptedHandler.Status(HttpStatusCode.Unauthorized));
        using var client = new HttpClient(new BearerTokenHandler(provider) { InnerHandler = api }) { BaseAddress = new Uri("http://hris.test/") };

        using var response = await client.GetAsync(new Uri("api/v1/employees", UriKind.Relative));

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        Assert.Equal(2, api.Calls);
    }

    [Fact]
    public void Missing_settings_are_named_before_any_call_is_made()
    {
        var options = new ApiSourceOptions { Name = "Hris", BaseUrl = new Uri("http://hris.test/") };

        var error = Assert.Throws<InvalidOperationException>(options.Validate);

        Assert.Contains("Hris__ClientId", error.Message, StringComparison.Ordinal);
        Assert.Contains("Hris__ClientSecret", error.Message, StringComparison.Ordinal);
    }
}

import assert from 'node:assert/strict';
import test from 'node:test';
import GitHub from '../node_modules/release-it/lib/plugin/github/GitHub.js';

test('release-it creates a GitHub release with debug logging disabled', async t => {
  const fetch = t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url, 'https://api.github.com/repos/fake-owner/fake-repo/releases');
    assert.equal(options.method, 'POST');
    const body = JSON.parse(options.body);
    assert.equal(body.tag_name, 'v1.2.3');
    assert.equal(body.body, 'Fixture release notes');
    return new Response(JSON.stringify({ id: 1, html_url: 'https://example.invalid/release' }), {
      status: 201,
      headers: { 'content-type': 'application/json' }
    });
  });

  const context = { tagName: 'v1.2.3', version: '1.2.3' };
  const github = new GitHub({
    namespace: 'github',
    options: { github: { releaseName: 'Release ${version}' } },
    container: {
      config: {
        isDebug: false,
        getContext: () => context,
        setContext: extras => Object.assign(context, extras)
      },
      log: { exec() {}, verbose() {} },
      prompt: { register() {} }
    }
  });
  t.mock.getter(github, 'token', () => 'fake-token');
  github.setContext({
    repo: { host: 'github.com', owner: 'fake-owner', project: 'fake-repo' },
    version: context.version,
    releaseNotes: 'Fixture release notes'
  });

  await github.createRelease();
  assert.equal(fetch.mock.callCount(), 1);
  assert.equal(context.isReleased, true);
});

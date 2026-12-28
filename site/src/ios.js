// Which iOS app is Glass: its team and bundle id. Passkeys made here work in that app, and
// glassdesk.dev/app links open in it.

/** Your own build with your own site: its id in IOS_APPS, separated by spaces. */
const apps = (env) => (env.IOS_APPS ? env.IOS_APPS.split(/[\s,]+/).filter(Boolean) : ['CDCFVD58KG.dev.glassdesk.app']);

/** /.well-known/apple-app-site-association */
export function appSiteAssociation(env) {
  return {
    webcredentials: { apps: apps(env) },
    applinks: { details: [{ appIDs: apps(env), components: [{ '/': '/app/*' }, { '/': '/app' }] }] },
  };
}

import { previewCloudflare } from "@jundle/cloudflare";

import config from "./jundle.config.ts";

const preview = await previewCloudflare(config);
console.log(`preview at ${preview.url}`);
if (preview.inspectorUrl) console.log(`inspector at ${preview.inspectorUrl}`);

import { deployCloudflare } from "@jundle/cloudflare";

import config from "./jundle.config.ts";

await deployCloudflare(config);

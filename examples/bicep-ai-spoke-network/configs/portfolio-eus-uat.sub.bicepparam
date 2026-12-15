using '../main.bicep'
extends './portfolio-eus-uat.bicepparam'

// Bicep 0.49.2 requires the helper import when evaluating inherited subnets.
#disable-next-line no-unused-imports
import { derivePortfolioSubnets } from '../functions.bicep'

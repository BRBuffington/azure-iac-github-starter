using '../main.bicep'
extends './runners-apn-eus-prd.bicepparam'

// Bicep 0.49.2 requires the helper import when evaluating inherited IDs.
#disable-next-line no-unused-imports
import { buildConventionSpokeRunnerSubnetId, exampleGovernanceTags } from '../functions.bicep'

using '../main.bicep'
extends './runners-apn-vnet-eus-prd.bicepparam'

// Bicep 0.49.2 requires the helper import when evaluating inherited tags.
#disable-next-line no-unused-imports
import { exampleGovernanceTags } from '../functions.bicep'

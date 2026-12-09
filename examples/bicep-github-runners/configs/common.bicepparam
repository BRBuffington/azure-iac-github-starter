using none
import { exampleGovernanceTags } from '../functions.bicep'
param orgPrefix = 'coe'
param dateModified = '2026-12-08'
param modifiedBy = 'platform@example.org'
param governanceTags = union(exampleGovernanceTags, { Environment: 'Dev' })

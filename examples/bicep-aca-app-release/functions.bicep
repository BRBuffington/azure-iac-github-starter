var regionShorts { *: string } = {
  eastus: 'eus'
  eastus2: 'eus2'
  centralus: 'cus'
  northcentralus: 'ncus'
  southcentralus: 'scus'
  westus: 'wus'
  westus2: 'wus2'
  westus3: 'wus3'
}

var alphanumeric = 'abcdefghijklmnopqrstuvwxyz0123456789'

@export()
func resolveRegionShort(location string, overrideShort string) string =>
  empty(overrideShort) ? (regionShorts[?toLower(location)] ?? toLower(location)) : toLower(overrideShort)

@export()
func cafContainerAppName(
  workloadName string,
  roleSuffix string,
  environmentName string,
  locationShort string,
  uniqueSeed string
) string =>
  compactAppName(
    replace(toLower('ca-${workloadName}-${roleSuffix}-${environmentName}-${locationShort}'), '_', '-'),
    uniqueSeed
  )

func compactAppName(stem string, uniqueSeed string) string =>
  (!hasValidChars(stem, '${alphanumeric}-') || contains(stem, '--') || endsWith(stem, '-'))
    ? fail('Container App naming tokens must use alphanumeric characters and single hyphens.')
    : length(stem) <= 32 ? stem : '${trimTrailingHyphen(take(stem, 26))}-${take(uniqueString(uniqueSeed), 5)}'

func trimTrailingHyphen(value string) string => endsWith(value, '-') ? take(value, length(value) - 1) : value

func validRepositorySegment(segment string) bool =>
  empty(segment)
    ? false
    : contains(alphanumeric, take(segment, 1)) && contains(
        alphanumeric,
        substring(segment, max(0, length(segment) - 1), 1)
      ) && hasValidChars(segment, '${alphanumeric}._-')

func hasValidChars(value string, alphabet string) bool =>
  empty(filter(range(0, length(value)), i => !contains(alphabet, substring(value, i, 1))))

@export()
func isPinnedImage(image string, registry string) bool => validImageParts(split(image, '@sha256:'), registry)

func validImageParts(parts string[], registry string) bool =>
  length(parts) == 2 && !empty(registry) && validRepositoryPath(split(parts[0], '/'), toLower(registry)) && validDigest(parts[?1] ?? '')

func validRepositoryPath(path string[], registry string) bool =>
  length(path) >= 2 && path[0] == registry && empty(filter(skip(path, 1), segment => !validRepositorySegment(segment)))

func validDigest(digest string) bool => length(digest) == 64 && hasValidChars(digest, '0123456789abcdef')

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$ProductUrl,

    [Parameter(Mandatory = $false)]
    [string]$Password = ""
)

function ConvertTo-SafeFileName {
    param([string]$Text)

    $safe = [System.Text.RegularExpressions.Regex]::Replace($Text, '[\\/:*?"<>|]', '_')
    $safe = $safe.Trim().Trim('.')
    if ([string]::IsNullOrWhiteSpace($safe)) { return "item" }
    return $safe
}

function Get-UniquePath {
    param([string]$Path)

    $candidate = $Path
    $index = 1
    while (Test-Path $candidate) {
        $candidate = "{0}-{1}" -f $Path, $index
        $index++
    }
    return $candidate
}

function Invoke-ShopifyGet {
    param(
        [Microsoft.PowerShell.Commands.WebRequestSession]$Session,
        [string]$Url
    )

    try {
        $response = Invoke-WebRequest -Uri $Url -WebSession $Session -UseBasicParsing -TimeoutSec 30
        return [PSCustomObject]@{
            Response   = $response
            Error      = $null
            StatusCode = $null
        }
    } catch {
        $status = $null
        if ($null -ne $_.Exception.Response) {
            try {
                $status = [int]$_.Exception.Response.StatusCode
            } catch {
                $status = $null
            }
        }
        return [PSCustomObject]@{
            Response   = $null
            Error      = $_.Exception.Message
            StatusCode = $status
        }
    }
}

function Test-ImageFile {
    param([string]$Path)

    if (-not (Test-Path $Path)) { return $false }
    $bytes = Get-Content -Path $Path -Encoding Byte -ReadCount 0
    if ($bytes.Count -lt 4) { return $false }

    # JPEG
    if ($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xD8 -and $bytes[2] -eq 0xFF) { return $true }
    # PNG
    if ($bytes[0] -eq 0x89 -and $bytes[1] -eq 0x50 -and $bytes[2] -eq 0x4E -and $bytes[3] -eq 0x47) { return $true }
    # GIF
    if ($bytes[0] -eq 0x47 -and $bytes[1] -eq 0x49 -and $bytes[2] -eq 0x46) { return $true }
    # WebP (RIFF....WEBP)
    if ($bytes.Count -ge 12 -and
        $bytes[0] -eq 0x52 -and $bytes[1] -eq 0x49 -and $bytes[2] -eq 0x46 -and $bytes[3] -eq 0x46 -and
        $bytes[8] -eq 0x57 -and $bytes[9] -eq 0x45 -and $bytes[10] -eq 0x42 -and $bytes[11] -eq 0x50
    ) { return $true }

    return $false
}

try {
    $uri = [System.Uri]$ProductUrl
} catch {
    throw "ProductUrl is not a valid URL: $ProductUrl"
}

if ($uri.AbsolutePath.ToLower() -notmatch '^/products/[^/?#]+') {
    throw "ProductUrl must be a product page path containing /products/handle."
}

if (-not ($uri.AbsolutePath -match '/products/([^/?#]+)')) {
    throw "Cannot parse product handle from URL path."
}
$handle = $matches[1]

$storeBase = "{0}://{1}" -f $uri.Scheme, $uri.Authority
$apiUrl = "{0}/products/{1}.json" -f $storeBase, $handle
$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession

$respObj = Invoke-ShopifyGet -Session $session -Url $apiUrl
if ($null -ne $respObj.Response) {
    # no auth needed
} elseif ($respObj.StatusCode -eq 401) {
    # password-protected store
    if ([string]::IsNullOrWhiteSpace($Password)) {
        if ($env:SHOPIFY_STORE_PASSWORD) {
            $Password = $env:SHOPIFY_STORE_PASSWORD
        } else {
            $Password = Read-Host "Store password (required for this store)"
            if ([string]::IsNullOrWhiteSpace($Password)) {
                throw "No password provided for password-protected store."
            }
        }
    }

    $loginBody = @{
        form_type = 'storefront_password'
        utf8      = "$( [char]0x2713 )"
        password  = $Password
    }
    $pwPage = Invoke-ShopifyGet -Session $session -Url ("{0}/password" -f $storeBase)
    if ($null -eq $pwPage.Response) {
        throw "Failed to open password page: $($pwPage.Error)"
    }

    try {
        Invoke-WebRequest -Uri ("{0}/password" -f $storeBase) -Method Post -Body $loginBody -WebSession $session -UseBasicParsing -TimeoutSec 30 | Out-Null
    } catch {
        throw "Password submit failed. Please check password."
    }

    $respObj = Invoke-ShopifyGet -Session $session -Url $apiUrl
    if ($null -eq $respObj.Response) {
        throw "Cannot fetch product JSON after login."
    }
} else {
    if ($respObj.StatusCode) {
        throw "Request failed. HTTP status: $($respObj.StatusCode). $($respObj.Error)"
    }
    throw "Request failed: $($respObj.Error)"
}

$rawJson = $respObj.Response.Content
$payload = $rawJson | ConvertFrom-Json -ErrorAction Stop
if (-not $payload.product) {
    throw "Returned JSON does not contain product object."
}
$product = $payload.product

$safeHandle = ConvertTo-SafeFileName -Text $product.handle
$folderName = "{0}_{1}" -f $safeHandle, $product.id
$outputRoot = Get-UniquePath -Path (Join-Path (Get-Location) $folderName)
$imagesDir = Join-Path $outputRoot 'images'
New-Item -ItemType Directory -Path $outputRoot | Out-Null
New-Item -ItemType Directory -Path $imagesDir | Out-Null

$jsonPath = Join-Path $outputRoot 'product.json'
$prettyPath = Join-Path $outputRoot 'product.pretty.json'
$infoPath = Join-Path $outputRoot 'product-info.txt'
$variantsPath = Join-Path $outputRoot 'variants.csv'
$manifestCsvPath = Join-Path $outputRoot 'image-manifest.csv'
$manifestPath = Join-Path $outputRoot 'manifest.json'
$pagePath = Join-Path $outputRoot 'product-page.html'

Set-Content -Path $jsonPath -Value $rawJson -Encoding utf8
Set-Content -Path $prettyPath -Value ($payload | ConvertTo-Json -Depth 20) -Encoding utf8

$productPageResp = Invoke-ShopifyGet -Session $session -Url $ProductUrl
if ($null -ne $productPageResp.Response) {
    Set-Content -Path $pagePath -Value $productPageResp.Response.Content -Encoding utf8
}

$infoLines = @(
    "ScrapedAt: $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))",
    "SourceUrl: $ProductUrl",
    "StoreBase: $storeBase",
    "ProductId: $($product.id)",
    "Title: $($product.title)",
    "Handle: $($product.handle)",
    "Vendor: $($product.vendor)",
    "Type: $($product.product_type)",
    "Tags: $($product.tags)",
    "CreatedAt: $($product.created_at)",
    "UpdatedAt: $($product.updated_at)",
    "PublishedAt: $($product.published_at)",
    "ImagesCount: $($product.images.Count)",
    "VariantsCount: $($product.variants.Count)"
)
if ($product.options) {
    $infoLines += ""
    $infoLines += "Options:"
    foreach ($opt in $product.options) {
        $infoLines += "- $($opt.name): $($opt.values -join ', ')"
    }
}
$infoLines += ""
$infoLines += "Description:"
$infoLines += $product.body_html
Set-Content -Path $infoPath -Value $infoLines -Encoding utf8

$variantRows = foreach ($variant in $product.variants) {
    [PSCustomObject]@{
        variant_id          = $variant.id
        title               = $variant.title
        sku                 = $variant.sku
        price               = $variant.price
        compare_at_price    = $variant.compare_at_price
        position            = $variant.position
        option1             = $variant.option1
        option2             = $variant.option2
        option3             = $variant.option3
        barcode             = $variant.barcode
        inventory_quantity  = $variant.inventory_quantity
        inventory_management = $variant.inventory_management
        available           = $variant.available
        image_id            = $variant.image_id
    }
}
$variantRows | Export-Csv -Path $variantsPath -NoTypeInformation -Encoding utf8

$downloadedRows = @()
$seen = @{}
$images = if ($product.images) { $product.images } else { @() }
foreach ($img in $images) {
    if (-not $img.src -or $seen.ContainsKey($img.src)) { continue }
    $seen[$img.src] = $true

    $position = 0
    if ($img.position -as [int]) { $position = [int]$img.position }

    $uriImg = [System.Uri]$img.src
    $ext = [System.IO.Path]::GetExtension($uriImg.AbsolutePath)
    if ([string]::IsNullOrWhiteSpace($ext)) { $ext = '.jpg' }

    $safeAlt = ''
    if (-not [string]::IsNullOrWhiteSpace($img.alt)) {
        $safeAlt = "_" + (ConvertTo-SafeFileName -Text $img.alt)
        if ($safeAlt.Length -gt 40) { $safeAlt = $safeAlt.Substring(0, 40) }
    }

    $baseName = ("{0:D2}_{1}_{2}x{3}{4}" -f $position, $img.id, $img.width, $img.height, $safeAlt)
    $fileName = "{0}{1}" -f $baseName, $ext
    $outFile = Join-Path $imagesDir $fileName

    try {
        Invoke-WebRequest -Uri $img.src -OutFile $outFile -UseBasicParsing -TimeoutSec 60
        $bytes = (Get-Item $outFile).Length
        if (Test-ImageFile -Path $outFile) {
            $status = 'ok'
        } else {
            $status = 'invalid image content'
            Remove-Item -Path $outFile -ErrorAction SilentlyContinue
            $bytes = 0
        }
    } catch {
        $bytes = 0
        $status = $_.Exception.Message
    }

    $downloadedRows += [PSCustomObject]@{
        position   = $position
        image_id   = $img.id
        width      = $img.width
        height     = $img.height
        alt        = $img.alt
        src        = $img.src
        file_name  = $fileName
        status     = $status
        size_bytes = $bytes
    }
}
$downloadedRows | Sort-Object position | Export-Csv -Path $manifestCsvPath -NoTypeInformation -Encoding utf8

$manifest = [PSCustomObject]@{
    scraped_at       = (Get-Date).ToString('s')
    source_url       = $ProductUrl
    store_base       = $storeBase
    product_id       = $product.id
    product_title    = $product.title
    product_handle   = $product.handle
    output_dir       = $outputRoot
    image_count      = $product.images.Count
    downloaded_count = $downloadedRows.Count
    variant_count    = $product.variants.Count
    files = @(
        'product.json',
        'product.pretty.json',
        'product-info.txt',
        'variants.csv',
        'image-manifest.csv',
        'product-page.html',
        'images/*'
    )
}
Set-Content -Path $manifestPath -Value ($manifest | ConvertTo-Json -Depth 20) -Encoding utf8

Write-Host "DONE"
Write-Host "Output: $outputRoot"
Write-Host "Images: $($downloadedRows.Count)"
